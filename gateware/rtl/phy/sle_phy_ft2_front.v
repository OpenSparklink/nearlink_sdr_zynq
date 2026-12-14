// SPDX-License-Identifier: AGPL-3.0-only
// Piloted FT2 pi/4-QPSK at 2 Msym/s. Accept one signed I/Q pair per
// s_valid at 16 MS/s; gaps between strobes do not advance sample time.
// cancel discards the entire candidate (also use for discontinuous IQ).
// llr_first/llr_last delimit each coded field; positive soft bits mean zero.
module sle_phy_ft2_front #(
    parameter [63:0] SYNC_WORD = 64'h6a28c4bd9d8eb6c5,
    parameter integer DATA_SYMBOLS = 1408,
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
    output wire [63:0] sync_sample,
    last_sample,
    output wire active,
    frame_start,
    llr_valid,
    llr_payload,
    llr_first,
    llr_last,
    output wire signed [7:0] llr
);
  localparam DATA_BITS = DATA_SYMBOLS > 1 ? $clog2(DATA_SYMBOLS) : 1;
  localparam [DATA_BITS-1:0] LAST_DATA_POS = DATA_SYMBOLS - 1;
  sle_phy_ft2_symbol_rx #(
      .DATA_BITS(DATA_BITS),
      .PILOT_INTERVAL(PILOT_INTERVAL),
      .LLR_SHIFT(LLR_SHIFT)
  ) symbols (
      .clk(clk),
      .rst(rst),
      .enable(enable),
      .cancel(cancel),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .s_sample(s_sample),
      .sync_word(SYNC_WORD),
      .last_data_pos(LAST_DATA_POS),
      .rate(2'd1),
      .half_sample(1'b0),
      .pilot4(1'b0),
      .no_data_pilot(1'b0),
      .sync_sample(sync_sample),
      .last_sample(last_sample),
      .active(active),
      .frame_start(frame_start),
      .llr_valid(llr_valid),
      .llr_payload(llr_payload),
      .llr_first(llr_first),
      .llr_last(llr_last),
      .llr(llr)
  );
endmodule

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

// Fixed 8-SPS acquisition. Samples in history are centered, band-limited ADC
// samples. Their physical labels include the FIR group-delay correction.
module sle_phy_ft2_capture (
    input wire clk,
    clear,
    search_enable,
    require_preamble,
    replay_enable,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [9:0] in_idx,
    input wire [30:0] ref_r,
    ref_i,
    input wire [63:0] sync_word,
    output reg start,
    output reg [9:0] sync_tag,
    output reg signed [11:0] carrier_step,
    output reg [11:0] carrier_end_phase,
    output reg [3:0] carrier_shift,
    output reg noisy_sync,
    output reg replay_valid,
    output wire signed [15:0] replay_i,
    replay_q,
    output reg [9:0] replay_idx
);
  wire f_valid;
  wire signed [15:0] fi, fq;
  wire [9:0] ftag;
  sle_phy_ft2_channel_filter filter (
      .clk(clk),
      .clear(clear),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .in_idx(in_idx),
      .valid(f_valid),
      .i(fi),
      .q(fq),
      .tag(ftag)
  );

  function [2:0] reference_angle(input [1:0] dibit, input even_symbol);
    reg [1:0] quarter;
    begin
      case (dibit)
        2'b00:   quarter = 0;
        2'b01:   quarter = 3;
        2'b10:   quarter = 1;
        default: quarter = 2;
      endcase
      reference_angle = {quarter, 1'b0} + even_symbol;
    end
  endfunction

  // Each new filtered sample has one lag-one-symbol product. Correlate its
  // two sign rails at all 31 known differential positions (same sample
  // phase). A component match votes independently of the other component.
  reg signed [15:0] past_i[0:7], past_q[0:7];
  reg signed [31:0] ii, qq, iq, qi;
  (* use_dsp = "yes" *) reg signed [32:0] dr, di;
  reg [327:0] rail_r, rail_i;
  wire [7:0] preamble_match;
  genvar pre;
  for (pre = 34; pre <= 41; pre = pre + 1) begin : preamble
    assign preamble_match[pre-34] = !rail_r[8*pre-1] && rail_i[8*pre-1] == (pre % 2 == 0);
  end
  reg pre_group, pre_score;
  reg [8:0] write_addr, addr_p, addr_d, addr_group, addr_score;
  reg [9:0] tag_p, tag_d, tag_group, tag_score;
  reg valid_p, valid_d, valid_group, valid_score;
  reg [8:0] warm;
  integer n;
  always @(posedge clk) begin
    if (f_valid) begin
      for (n = 7; n > 0; n = n - 1) begin
        past_i[n] <= past_i[n-1];
        past_q[n] <= past_q[n-1];
      end
      past_i[0] <= fi;
      past_q[0] <= fq;
      ii <= fi * past_i[7];
      qq <= fq * past_q[7];
      iq <= fi * past_q[7];
      qi <= fq * past_i[7];
      addr_p <= write_addr;
      tag_p <= ftag;
    end
    if (valid_p) begin
      dr <= $signed({ii[31], ii}) + $signed({qq[31], qq});
      di <= $signed({qi[31], qi}) - $signed({iq[31], iq});
      addr_d <= addr_p;
      tag_d <= tag_p;
    end
    if (valid_d) begin
      pre_group <= warm == 328 && (&preamble_match);
      rail_r <= {rail_r[326:0], dr[32]};
      rail_i <= {rail_i[326:0], di[32]};
      addr_group <= addr_d;
      tag_group <= tag_d;
    end
    if (valid_group) begin
      pre_score  <= pre_group;
      addr_score <= addr_group;
      tag_score  <= tag_group;
    end
    if (clear) begin
      valid_p <= 0;
      valid_d <= 0;
      valid_group <= 0;
      valid_score <= 0;
      warm <= 0;
    end else begin
      valid_p <= f_valid;
      valid_d <= valid_p;
      valid_group <= valid_d && warm >= 256;
      valid_score <= valid_group;
      if (valid_d && warm != 328) warm <= warm + 1'b1;
    end
  end
  wire [1:0] votes[0:31];
  genvar k;
  for (k = 0; k < 31; k = k + 1) begin : diff_ref
    wire r, i;
    if (k == 0) begin
      assign r = dr[32];
      assign i = di[32];
    end else begin
      assign r = rail_r[8*k-1];
      assign i = rail_i[8*k-1];
    end
    assign votes[k] = {1'b0, r == ref_r[k]} + {1'b0, i == ref_i[k]};
  end
  assign votes[31] = 0;
  wire [3:0] group_score[0:7];
  for (k = 0; k < 8; k = k + 1) begin : group
    reg [3:0] sum;
    always @(posedge clk)
      if (valid_d)
        sum <= votes[4*k] + votes[4*k+1] + votes[4*k+2] + votes[4*k+3];
    assign group_score[k] = sum;
  end
  reg [5:0] score;
  always @(posedge clk)
    if (valid_group)
      score<=group_score[0]+group_score[1]+group_score[2]+group_score[3]
        +group_score[4]+group_score[5]+group_score[6]+group_score[7];

  // One eight-sample search window, ranked by component agreements. Use
  // the midpoint for equal scores, including the flat eight-phase NRZ case.
  localparam IDLE=0, RANK=1, READ=2, CORR=3, ANGLE=4, ROTATE=5,
             QUALITY=6, TEST_Q=7, INIT_PHASE=8, PUBLISH=9, CENTER=10,
             ALIGN=11, POWER=12;
  // A score of 48 selects at least 48 agreeing I/Q rails out of 62.
  // Only one peak from this window reaches CFO estimation and coherent Q.
  reg [3:0] state;
  reg [2:0] offset, best_first, best_last;
  reg [5:0] best_score;
  reg [8:0] first_addr, peak_addr;
  reg [9:0] first_tag, peak_tag;
  wire [ 3:0] mid = ({1'b0, best_first} + {1'b0, best_last} + 1'b1) >> 1;
  reg  [ 5:0] index;

  // At continuous input the oldest confirmation read is 248 sync
  // samples plus the eight-phase ranking window and the score pipeline
  // behind the writer. The subsequent stride-eight reads catch up. Body
  // replay starts less than 192 input samples behind the live writer.
  // Separate simple dual-port banks allow a candidate and the current
  // packet body to read on the same clock even when the ADC never stalls.
  reg  [ 8:0] read_addr;
  wire [31:0] read_iq;
  (* keep_hierarchy="yes" *) sle_phy_ft2_iq_history #(
      .OUTPUT_REG(1)
  ) confirmation_history (
      .clk(clk),
      .wr(f_valid),
      .wr_addr(write_addr),
      .wr_data({fi, fq}),
      .rd(1'b1),
      .rd_addr(read_addr),
      .rd_data(read_iq)
  );
  always @(posedge clk) begin
    if (clear) write_addr <= 0;
    else if (f_valid) write_addr <= write_addr + 1'b1;
  end
  reg replaying;
  reg [8:0] body_addr;
  reg [9:0] next_tag;
  wire read_body = replay_enable && replaying && body_addr != write_addr;
  (* keep_hierarchy="yes" *) sle_phy_ft2_iq_history replay_history (
      .clk(clk),
      .wr(f_valid),
      .wr_addr(write_addr),
      .wr_data({fi, fq}),
      .rd(read_body),
      .rd_addr(body_addr),
      .rd_data({replay_i, replay_q})
  );
  always @(posedge clk) begin
    replay_valid <= read_body;
    if (read_body) begin
      replay_idx <= next_tag;
      body_addr  <= body_addr + 1'b1;
      next_tag   <= next_tag + 1'b1;
    end
    if (clear) begin
      replaying <= 0;
      replay_valid <= 0;
    end else if (state == PUBLISH) begin
      replaying <= 1;
      replay_valid <= 0;
      body_addr <= peak_addr - 7;
      next_tag <= peak_tag - 7;
    end
  end

  // Despread the selected 32 samples. The eight possible known angles
  // need only swaps/signs and the pi/4 coefficient 90/128. A common
  // factor 1/2 provides headroom for arbitrary full-scale complex samples.
  reg [63:0] word_shift;
  reg [2:0] angle, read_angle;
  always @(posedge clk) read_angle <= angle;
  wire signed [15:0] yi = read_iq[31:16], yq = read_iq[15:0];
  wire signed [16:0] ys = $signed(yi) + $signed(yq), yd = $signed(yq) - $signed(yi);
  function signed [24:0] times90(input signed [16:0] x);
    reg signed [20:0] times9;
    begin
      times9  = (x <<< 3) + x;
      times90 = (times9 <<< 3) + (times9 <<< 1);
    end
  endfunction
  wire signed [24:0] scaled_s = times90(ys), scaled_d = times90(yd);
  wire signed [15:0] sum45 = scaled_s >>> 8, dif45 = scaled_d >>> 8;
  reg signed [15:0] z_i, z_q;
  always @(posedge clk) begin
    case (read_angle)
      0: begin
        z_i <= yi >>> 1;
        z_q <= yq >>> 1;
      end
      1: begin
        z_i <= sum45;
        z_q <= dif45;
      end
      2: begin
        z_i <= yq >>> 1;
        z_q <= -(yi >>> 1);
      end
      3: begin
        z_i <= dif45;
        z_q <= -sum45;
      end
      4: begin
        z_i <= -(yi >>> 1);
        z_q <= -(yq >>> 1);
      end
      5: begin
        z_i <= -sum45;
        z_q <= -dif45;
      end
      6: begin
        z_i <= -(yq >>> 1);
        z_q <= yi >>> 1;
      end
      default: begin
        z_i <= -dif45;
        z_q <= sum45;
      end
    endcase
  end
  (* ram_style = "distributed" *) reg [31:0] block_iq[0:31];
  reg signed [18:0] group_i, group_q;
  reg signed [15:0] previous_group_i, previous_group_q;
  wire signed [18:0] next_group_i = group_i + z_i, next_group_q = group_q + z_q;
  reg signed [15:0] group_mean_i, group_mean_q;
  reg [5:0] returned;
  reg issued, ram_valid, read_valid, mean_valid;
  reg lag_valid;
  reg signed [32:0] slope_r, slope_i;
  reg signed [20:0] vec_x, vec_y;
  reg signed [12:0] vec_angle;
  reg [3:0] iteration;
  function signed [12:0] atan_step(input [3:0] idx);
    case (idx)
      0: atan_step = 512;
      1: atan_step = 302;
      2: atan_step = 160;
      3: atan_step = 81;
      4: atan_step = 41;
      5: atan_step = 20;
      6: atan_step = 10;
      7: atan_step = 5;
      8: atan_step = 3;
      9: atan_step = 1;
      default: atan_step = 1;
    endcase
  endfunction

  reg  [11:0] oscillator;
  wire [ 6:0] osc_addr = oscillator[11:5] + oscillator[4];
  wire signed [8:0] coeff_c, coeff_s;
  sle_phy_ft2_cosine cx (
      osc_addr,
      coeff_c
  );
  sle_phy_ft2_cosine sx (
      7'd32 - osc_addr,
      coeff_s
  );
  reg square_cycle, rotated_valid, square_valid;
  reg signed [21:0] acc_i, acc_q;
  reg  [36:0] energy;
  reg  [43:0] mag2;
  wire [31:0] mean_energy = energy[36:5];
  wire [46:0] quality_lhs = ({3'd0, mag2} << 2) + mag2;
  wire [43:0] quality_rhs = ({7'd0, energy} << 6) + ({7'd0, energy} << 3);
  wire [43:0] noisy_limit = ({7'd0, energy} << 5) - ({7'd0, energy} << 2);
  wire signed [15:0] x, y;
  assign {x, y} = block_iq[index[4:0]];
  reg signed [24:0] operand_a[0:3];
  reg signed [17:0] operand_b[0:3];
  // READ correlates adjacent means; ROTATE alternates complex rotation and
  // input power. QUALITY uses a*a = a*unsigned(a[16:0]) + (a*signed(a[21:17]) << 17).
  always @* begin
    case (state)
      ROTATE: begin
        operand_a[0] = x;
        operand_a[1] = y;
        operand_a[2] = y;
        operand_a[3] = x;
        operand_b[0] = square_cycle ? x : $signed(coeff_c);
        operand_b[1] = square_cycle ? y : $signed(coeff_s);
        operand_b[2] = coeff_c;
        operand_b[3] = coeff_s;
      end
      QUALITY: begin
        operand_a[0] = acc_i;
        operand_a[1] = acc_q;
        operand_a[2] = acc_i;
        operand_a[3] = acc_q;
        operand_b[0] = $signed({1'b0, acc_i[16:0]});
        operand_b[1] = $signed({1'b0, acc_q[16:0]});
        operand_b[2] = $signed(acc_i[21:17]);
        operand_b[3] = $signed(acc_q[21:17]);
      end
      default: begin
        operand_a[0] = group_mean_i;
        operand_a[1] = group_mean_q;
        operand_a[2] = group_mean_q;
        operand_a[3] = group_mean_i;
        operand_b[0] = previous_group_i;
        operand_b[1] = previous_group_q;
        operand_b[2] = previous_group_i;
        operand_b[3] = previous_group_q;
      end
    endcase
  end
  wire signed [42:0] product[0:3];
  for (k = 0; k < 4; k = k + 1) begin : confirmation_mult
    // A physical boundary prevents synthesis from duplicating the multiply
    // into each downstream MAC that consumes its registered result.
    (* keep_hierarchy="yes" *)
    sle_phy_ft2_product multiplier (
        .clk(clk),
        .a  (operand_a[k]),
        .b  (operand_b[k]),
        .p  (product[k])
    );
  end
  // Keep both additions modulo 2**33, including full-scale products.
  (* use_dsp = "yes" *) wire [32:0] slope_delta_r = product[0][32:0] + product[1][32:0];
  (* use_dsp = "yes" *) wire [32:0] slope_delta_i = product[2][32:0] - product[3][32:0];
  (* use_dsp = "yes" *) wire [32:0] slope_next_r = slope_r + slope_delta_r;
  (* use_dsp = "yes" *) wire [32:0] slope_next_i = slope_i + slope_delta_i;
  wire signed [25:0] rotated_i = $signed(product[0][24:0]) + $signed(product[1][24:0]);
  wire signed [25:0] rotated_q = $signed(product[2][24:0]) - $signed(product[3][24:0]);
  wire [43:0] squared_magnitude = (product[0] + product[1]) + ((product[2] + product[3]) <<< 17);

  // Reserve two magnitude bits for the 1.647 CORDIC gain and diagonal input.
  // Scale both rails together, in groups of four bits, before sign folding.
  wire signed [32:0] vx = state == CORR ? slope_r : $signed(acc_i);
  wire signed [32:0] vy = state == CORR ? slope_i : $signed(acc_q);
  wire [31:0] significant = (vx[31:0] ^ {32{vx[32]}}) | (vy[31:0] ^ {32{vy[32]}});
  wire [31:0] norm16 = |significant[31:16] ? significant : significant << 16;
  wire [31:0] norm8 = |norm16[31:24] ? norm16 : norm16 << 8;
  wire [4:0] norm_shift = {~|significant[31:16], ~|norm16[31:24], ~|norm8[31:28], 2'b0};
  wire signed [32:0] normalized_x = vx <<< norm_shift, normalized_y = vy <<< norm_shift;
  wire signed [20:0] initial_x = $signed(normalized_x[32:14]);
  wire signed [20:0] initial_y = $signed(normalized_y[32:14]);
  // Share each CORDIC adder across both rotation directions. The low
  // bit creates the subtraction carry-in without changing the 21-bit wrap.
  wire signed [20:0] step_x = vec_y >>> iteration;
  wire signed [20:0] step_y = vec_x >>> iteration;
  wire signed [12:0] step_angle = atan_step(iteration);
  wire subtract_x = vec_y[20];
  wire subtract_y = !subtract_x;
  wire [21:0] next_x = {vec_x, 1'b1} + {step_x ^ {21{subtract_x}}, subtract_x};
  wire [21:0] next_y = {vec_y, 1'b1} + {step_y ^ {21{subtract_y}}, subtract_y};
  wire [13:0] next_angle = {vec_angle, 1'b1} + {step_angle ^ {13{subtract_x}}, subtract_x};
  always @(posedge clk) begin
    if (read_valid) block_iq[returned[4:0]] <= {z_i, z_q};
  end
  always @(posedge clk) begin
    start <= 0;
    issued <= state == READ && index < 32;
    ram_valid <= issued;
    read_valid <= ram_valid;
    mean_valid <= read_valid && returned >= 8 && returned[2:0] == 7;
    lag_valid <= mean_valid;
    rotated_valid <= state == ROTATE && index < 32 && !square_cycle;
    square_valid <= state == ROTATE && index < 32 && square_cycle;
    if (read_valid) begin
      if (returned[2:0] == 7) begin
        previous_group_i <= group_mean_i;
        previous_group_q <= group_mean_q;
        group_mean_i <= next_group_i[18:3];
        group_mean_q <= next_group_q[18:3];
        group_i <= 0;
        group_q <= 0;
      end else begin
        group_i <= next_group_i;
        group_q <= next_group_q;
      end
      returned <= returned + 1'b1;
    end
    if (lag_valid) begin
      slope_r <= slope_next_r;
      slope_i <= slope_next_i;
    end
    if (rotated_valid) begin
      acc_i <= acc_i + (rotated_i >>> 7);
      acc_q <= acc_q + (rotated_q >>> 7);
    end
    if (square_valid) energy <= energy + product[0][31:0] + product[1][31:0];
    if (clear) begin
      state <= IDLE;
      start <= 0;
      read_valid <= 0;
      lag_valid <= 0;
      issued <= 0;
      ram_valid <= 0;
      mean_valid <= 0;
      rotated_valid <= 0;
      square_valid <= 0;
    end else
      case (state)
        IDLE:
        if (search_enable && valid_score && (!require_preamble || pre_score) && score >= 48) begin
          first_addr <= addr_score;
          first_tag <= tag_score;
          best_score <= score;
          best_first <= 0;
          best_last <= 0;
          offset <= 1;
          state <= RANK;
        end
        RANK:
        if (valid_score) begin
          if (!require_preamble || pre_score) begin
            if (score > best_score) begin
              best_score <= score;
              best_first <= offset;
              best_last  <= offset;
            end else if (score == best_score && offset == best_last + 1'b1) best_last <= offset;
          end
          offset <= offset + 1'b1;
          if (offset == 7) state <= CENTER;
        end
        CENTER: begin
          peak_addr <= first_addr + mid;
          peak_tag <= first_tag + mid;
          read_addr <= first_addr + mid - 248;
          word_shift <= sync_word;
          index <= 0;
          returned <= 0;
          slope_r <= 0;
          slope_i <= 0;
          group_i <= 0;
          group_q <= 0;
          state <= READ;
        end
        READ: begin
          if (index < 32) begin
            angle <= reference_angle(word_shift[1:0], !index[0]);
            word_shift <= word_shift >> 2;
            read_addr <= read_addr + 8;
            index <= index + 1'b1;
          end else if (returned == 32 && !mean_valid && !lag_valid) state <= CORR;
        end
        CORR, INIT_PHASE: begin
          vec_x <= vx[32] ? -initial_x : initial_x;
          vec_y <= vx[32] ? -initial_y : initial_y;
          vec_angle <= vx[32] ? (vy[32] ? -13'sd2048 : 13'sd2048) : 0;
          iteration <= 0;
          state <= state == CORR ? ANGLE : ALIGN;
        end
        ANGLE, ALIGN: begin
          if (iteration < 11) begin
            vec_x <= next_x[21:1];
            vec_y <= next_y[21:1];
            vec_angle <= next_angle[13:1];
            iteration <= iteration + 1'b1;
          end else if (state == ANGLE) begin
            carrier_step <= (vec_angle + 13'sd4) >>> 3;
            index <= 0;
            oscillator <= 0;
            square_cycle <= 0;
            acc_i <= 0;
            acc_q <= 0;
            energy <= 0;
            state <= ROTATE;
          end else begin
            carrier_end_phase <= vec_angle + ((carrier_step <<< 5) - carrier_step);
            state <= PUBLISH;
          end
        end
        ROTATE: begin
          if (index < 32) begin
            square_cycle <= !square_cycle;
            if (square_cycle) begin
              oscillator <= oscillator + carrier_step;
              index <= index + 1'b1;
            end
          end else if (!square_valid) state <= QUALITY;
        end
        QUALITY: state <= POWER;
        POWER: begin
          mag2  <= squared_magnitude;
          state <= TEST_Q;
        end
        TEST_Q: begin
          // Q = 7/8 corresponds to roughly 8.5 dB signal-to-error power.
          // Reduce timing bandwidth when the sync error exceeds this level.
          noisy_sync <= mag2 < noisy_limit;
          carrier_shift <= 0;
          for (n = 1; n <= 10; n = n + 1)
          if (mean_energy >= (32'd1 << (2 * (n + 4)))) carrier_shift <= n;
          state <= energy != 0 && quality_lhs >= quality_rhs ? INIT_PHASE : IDLE;
        end
        PUBLISH: begin
          sync_tag <= peak_tag - 248;
          start <= 1;
          state <= IDLE;
        end
        default: state <= IDLE;
      endcase
  end
endmodule

module sle_phy_ft2_product (
    input wire clk,
    input wire signed [24:0] a,
    input wire signed [17:0] b,
    output reg signed [42:0] p
);
  always @(posedge clk) p <= a * b;
endmodule

module sle_phy_ft2_channel_filter (
    input wire clk,
    clear,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [9:0] in_idx,
    output reg valid,
    output wire signed [15:0] i,
    q,
    output reg [9:0] tag
);
  // 17 symmetric integer RRC taps at 8 SPS. Sum=64, center delay=8 samples.
  reg valid_stage1, valid_stage2, valid_stage3;
  // After a flush the first input seeds the FIR's physical center. The
  // accepted input and output strobes then enumerate the same ordered stream.
  always @(posedge clk) begin
    if (valid) tag <= tag + 1'b1;
    else if (!(valid_stage1 || valid_stage2 || valid_stage3)) tag <= in_idx - 10'd8;
    valid_stage1 <= s_valid;
    valid_stage2 <= valid_stage1;
    valid_stage3 <= valid_stage2;
    valid <= valid_stage3;
    if (clear) begin
      valid_stage1 <= 0;
      valid_stage2 <= 0;
      valid_stage3 <= 0;
      valid <= 0;
    end
  end
  genvar k;
  for (k = 0; k < 2; k = k + 1) begin : rail
    wire signed [15:0] x = k == 0 ? s_i : s_q;
    reg signed [15:0] taps[1:16];
    reg signed [16:0] pair[0:7], center;
    reg signed [20:0] a, b, c, d;
    reg signed [21:0] ab, cd;
    reg signed [22:0] sum;
    integer j;
    always @(posedge clk) begin
      if (s_valid) begin
        for (j = 16; j > 1; j = j - 1) taps[j] <= taps[j-1];
        taps[1] <= x;
        pair[0] <= x + taps[16];
        for (j = 2; j < 8; j = j + 1) pair[j] <= taps[j] + taps[16-j];
        center <= taps[8];
      end
      a   <= -pair[0] + pair[2] + 3 * pair[3];
      b   <= (pair[4] <<< 2) + 6 * pair[5];
      c   <= 7 * pair[6];
      d   <= (pair[7] + center) <<< 3;
      ab  <= a + b;
      cd  <= c + d;
      sum <= ab + cd;
    end
    wire signed [15:0] clipped = sum > 2097151 ? 16'sh7fff : sum < -2097152 ? 16'sh8000 : sum[21:6];
    if (k == 0) assign i = clipped;
    else assign q = clipped;
  end
endmodule

// Signed Q7 coefficient from a 128-position oscillator.
module sle_phy_ft2_cosine (
    input wire [6:0] phase,
    output wire signed [8:0] value
);
  wire [5:0] idx = phase[5] ? 6'd32 - {1'b0, phase[4:0]} : {1'b0, phase[4:0]};
  reg  [7:0] magnitude;
  always @*
    case (idx)
      6'd0: magnitude = 8'd128;
      6'd1: magnitude = 8'd128;
      6'd2: magnitude = 8'd127;
      6'd3: magnitude = 8'd127;
      6'd4: magnitude = 8'd126;
      6'd5: magnitude = 8'd124;
      6'd6: magnitude = 8'd122;
      6'd7: magnitude = 8'd121;
      6'd8: magnitude = 8'd118;
      6'd9: magnitude = 8'd116;
      6'd10: magnitude = 8'd113;
      6'd11: magnitude = 8'd110;
      6'd12: magnitude = 8'd106;
      6'd13: magnitude = 8'd103;
      6'd14: magnitude = 8'd99;
      6'd15: magnitude = 8'd95;
      6'd16: magnitude = 8'd91;
      6'd17: magnitude = 8'd86;
      6'd18: magnitude = 8'd81;
      6'd19: magnitude = 8'd76;
      6'd20: magnitude = 8'd71;
      6'd21: magnitude = 8'd66;
      6'd22: magnitude = 8'd60;
      6'd23: magnitude = 8'd55;
      6'd24: magnitude = 8'd49;
      6'd25: magnitude = 8'd43;
      6'd26: magnitude = 8'd37;
      6'd27: magnitude = 8'd31;
      6'd28: magnitude = 8'd25;
      6'd29: magnitude = 8'd19;
      6'd30: magnitude = 8'd13;
      6'd31: magnitude = 8'd6;
      6'd32: magnitude = 8'd0;
      default: magnitude = 0;
    endcase
  assign value = phase[6] ^ phase[5] ? -$signed({1'b0, magnitude}) : $signed({1'b0, magnitude});
endmodule
// Coherent pi/4-QPSK. Phase is in turns/4096 and seed_phase is the
// channel phase at the last sync symbol. One complex center every >=7 clk.
module sle_phy_ft2_carrier #(
    parameter integer LLR_SHIFT = 6
) (
    input wire clk,
    rst,
    cancel,
    seed_valid,
    input wire [11:0] seed_phase,
    input wire signed [11:0] seed_step,
    input wire [3:0] seed_shift,
    input wire symbol_valid,
    symbol_pilot,
    symbol_odd,
    input wire signed [15:0] symbol_i,
    symbol_q,
    input wire raw_owner,
    input wire [1:0] turn,
    input wire signed [15:0] previous_i,
    previous_q,
    output wire hard_i,
    hard_q,
    output wire soft_valid,
    output wire signed [7:0] soft_i,
    soft_q
);
  reg [11:0] phase;
  // Keep the half-LSB rounding bias in the accumulator across rate updates.
  reg signed [21:0] rounded_rate;
  reg [3:0] gain_shift;
  reg [5:0] valid;
  reg [4:0] pilot;
  // Combine derotation of the carrier and of the alternating constellation.
  wire [11:0] angle = phase - (symbol_odd ? 12'd512 : 12'd0) + 12'd16;
  wire signed [8:0] sn, cs;
  sle_phy_ft2_cosine symbol_cos (
      angle[11:5],
      cs
  );
  sle_phy_ft2_cosine symbol_sin (
      7'd32 - angle[11:5],
      sn
  );
  wire signed [15:0] ref_i = raw_owner ? previous_i : {{7{cs[8]}}, cs};
  wire signed [15:0] ref_q = raw_owner ? previous_q : {{7{sn[8]}}, sn};
  reg signed [31:0] ic, qs, qc, isine;
  (* use_dsp = "yes" *) reg signed [32:0] body_re, body_im;
  always @(posedge clk) begin
    ic <= symbol_i * ref_i;
    qs <= symbol_q * ref_q;
    qc <= symbol_q * ref_i;
    isine <= symbol_i * ref_q;
    if (valid[0]) begin
      body_re <= $signed(ic) + $signed(qs);
      body_im <= $signed(qc) - $signed(isine);
    end
  end
  reg signed [32:0] raw_axis_i, raw_axis_q;
  always @* begin
    case (turn)
      0: begin
        raw_axis_i = body_re;
        raw_axis_q = body_im;
      end
      1: begin
        raw_axis_i = -body_im;
        raw_axis_q = body_re;
      end
      2: begin
        raw_axis_i = -body_re;
        raw_axis_q = -body_im;
      end
      3: begin
        raw_axis_i = body_im;
        raw_axis_q = -body_re;
      end
    endcase
  end

  function signed [7:0] soft_bit(input signed [32:0] axis);
    reg signed [32:0] scaled;
    begin
      scaled = axis >>> LLR_SHIFT;
      if (scaled > 127) soft_bit = 8'sd127;
      else if (scaled < -127) soft_bit = -8'sd127;
      else soft_bit = scaled[7:0];
    end
  endfunction
  assign hard_i = raw_axis_i[32];
  assign hard_q = raw_axis_q[32];
  wire signed [25:0] axis_i = body_re[25:0], axis_q = body_im[25:0];
  reg signed [26:0] residual_i, residual_q;
  wire neg_i = axis_i[25] && !pilot[1];
  wire neg_q = axis_q[25] && !pilot[1];
  wire signed [26:0] ext_i = {axis_i[25], axis_i};
  wire signed [26:0] ext_q = {axis_q[25], axis_q};
  function signed [7:0] soft_axis(input signed [25:0] val, input [3:0] shift);
    reg signed [25:0] scaled;
    begin
      scaled = (val >>> 7) >>> shift;
      if (LLR_SHIFT > 6) scaled = scaled >>> (LLR_SHIFT - 6);
      if (LLR_SHIFT < 6) scaled = scaled <<< (6 - LLR_SHIFT);
      if (scaled > 127) soft_axis = 8'sd127;
      else if (scaled < -127) soft_axis = -8'sd127;
      else soft_axis = scaled[7:0];
    end
  endfunction
  wire [26:0] abs_i = residual_i[26] ? -residual_i : residual_i;
  wire [26:0] abs_q = residual_q[26] ? -residual_q : residual_q;
  reg [26:0] small_axis, large_axis;
  reg [2:0] orientation, next_orientation;
  reg upper, outer;
  reg [30:0] boundary, small16_q;
  reg [7:0] coherent_soft, raw_second;
  reg coherent_valid;
  assign soft_valid = raw_owner ? valid[1] : coherent_valid;
  assign soft_q = raw_owner ? soft_bit(raw_axis_q) : coherent_soft;
  assign soft_i = raw_owner ? raw_second : coherent_soft;
  wire signed [25:0] selected_axis = valid[1] ? axis_q : axis_i;
  always @(posedge clk) begin
    raw_second <= soft_bit(raw_axis_i);
    coherent_soft <= soft_axis(selected_axis, gain_shift);
  end
  // Select the half-octant first. Subtract the registered 3L from either
  // 16L or 8L to form its remaining strict threshold (13L or 5L).
  wire [26:0] magnitude = abs_q > abs_i ? abs_q : abs_i;
  wire [28:0] triple_magnitude = {magnitude, 1'b0} + magnitude;
  reg [28:0] triple_large;
  wire high_half = {small_axis, 1'b0} > large_axis;
  wire [2:0] octant = upper ? (small16_q > boundary ? 4 : 3)
                             : (small16_q > boundary ? 2 : {2'b0,outer});
  wire [4:0] quadrant = next_orientation[2] ? 5'd8 - octant : {2'b0, octant};
  wire [4:0] half_turn = next_orientation[1] ? 5'd16 - quadrant : quadrant;
  wire [4:0] signed_sector = next_orientation[0] ? -half_turn : half_turn;
  reg signed [11:0] error;
  reg pilot_error;
  wire signed [11:0] proportional = pilot_error ? (error >>> 2) : (error >>> 3);
  always @(posedge clk) begin
    if (rst || cancel || seed_valid) begin
      valid <= 0;
      coherent_valid <= 0;
      phase <= seed_phase + seed_step;
      rounded_rate <= {seed_step, 10'd512};
      gain_shift <= seed_shift;
    end else begin
      valid <= {valid[4:0], symbol_valid};
      coherent_valid <= valid[1];
      if (valid[5]) begin
        phase <= phase + rounded_rate[21:10] + proportional;
        rounded_rate <= rounded_rate + {{10{error[11]}}, error};
      end
    end
  end
  // Data registers run freely. Valid bits qualify all feedback and outputs.
  always @(posedge clk) begin
    pilot <= {pilot[3:0], symbol_pilot};
    residual_i <= (neg_i ? -ext_i : ext_i) + (neg_q ? -ext_q : ext_q);
    residual_q <= (neg_i ? -ext_q : ext_q) - (neg_q ? -ext_i : ext_i);
    small_axis <= abs_q > abs_i ? abs_i : abs_q;
    large_axis <= magnitude;
    triple_large <= triple_magnitude;
    orientation <= {abs_q > abs_i, residual_i[26], residual_q[26]};
    upper <= high_half;
    outer <= {small_axis, 3'b0} > large_axis;
    small16_q <= {small_axis, 4'b0};
    boundary <= (high_half ? {large_axis, 4'b0} : {1'b0, large_axis, 3'b0}) - triple_large;
    next_orientation <= orientation;
    error <= {signed_sector, 7'b0};
    pilot_error <= pilot[4];
  end
endmodule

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
