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
    output wire llr_valid,
    llr_payload,
    llr_first,
    llr_last,
    output wire signed [7:0] llr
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
  reg [9:0] latest_idx;
  wire [9:0] in_idx = latest_idx + 10'd1;
  always @(posedge clk) begin
    if (s_valid) begin
      latest_sample <= s_sample;
      latest_half   <= half_sample;
    end
    if (rst) latest_idx <= 0;
    else if (s_valid) latest_idx <= in_idx;
  end

  reg  raw_owner;
  reg  odd_symbol;
  wire payload;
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

  reg [2:0] replay_phase, symbol_phase;
  reg [3:0] body_warm;
  reg narrow_timing;
  wire filtered_valid, timing_ready;
  wire [2:0] filtered_phase;
  wire [1:0] phase_step;
  wire raw_input = raw_owner || !active;
  wire diff_valid = raw_input ? raw_diff_valid : filtered_valid;
  wire [2:0] phase = raw_input ? raw_phase : filtered_phase;
  wire symbol_strobe = diff_valid && active && (raw_owner || body_warm >= 12) && phase == symbol_phase + 3'd1;
  wire [9:0] body_idx = raw_owner ? in_idx : replay_idx;
  wire [2:0] input_phase = raw_owner ? raw_input_phase : replay_phase;
  wire interpolate = active && (raw_owner ? s_valid : replay_valid && body_warm >= 9)
                         && input_phase == symbol_phase + 3'd1;

  // Commit halfway between decisions so adding one to the selected phase
  // cannot strobe the immediately following input sample a second time.
  wire commit = timing_ready && diff_valid && phase == (symbol_phase ^ 3'd4);
  always @(posedge clk) begin
    if (clear || take_sync) begin
      replay_phase <= 1;
      body_warm <= 0;
      if (take_sync) begin
        symbol_phase  <= raw_claim ? raw_center_phase : 0;
        narrow_timing <= !raw_claim && noisy_sync;
      end
    end else begin
      if (replay_valid) begin
        replay_phase <= replay_phase + 1'b1;
        if (body_warm != 15) body_warm <= body_warm + 1'b1;
      end
      if (commit) begin
        case (phase_step)
          2'b01:   symbol_phase <= symbol_phase + 1'b1;
          2'b10:   symbol_phase <= symbol_phase - 1'b1;
          default: ;
        endcase
      end
    end
  end

  wire center_valid;
  wire signed [15:0] center_i, center_q;
  wire [9:0] decision_idx;
  sle_phy_ft2_timing_loop timing (
      .clk(clk),
      .clear(clear || take_sync),
      .replay_valid(replay_valid),
      .replay_phase(replay_phase),
      .replay_i(replay_i),
      .replay_q(replay_q),
      .raw_input(raw_input),
      .raw_owner(raw_owner),
      .raw_error(raw_error),
      .s_i(s_i),
      .s_q(s_q),
      .raw_i0(raw_i0),
      .raw_q0(raw_q0),
      .raw_i1(raw_i1),
      .raw_q1(raw_q1),
      .diff_valid(diff_valid),
      .symbol_strobe(symbol_strobe),
      .narrow_timing(narrow_timing),
      .commit(commit),
      .interpolate(interpolate),
      .body_idx(body_idx),
      .filtered_valid(filtered_valid),
      .filtered_phase(filtered_phase),
      .timing_ready(timing_ready),
      .phase_step(phase_step),
      .center_valid(center_valid),
      .center_i(center_i),
      .center_q(center_q),
      .decision_idx(decision_idx)
  );

  reg first_center;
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

  wire pilot, end_symbol, payload_done;
  reg [1:0] prev_turn;
  wire [1:0] turn = prev_turn + odd_symbol;
  wire decision_valid;
  wire hard_i, hard_q;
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

  sle_phy_ft2_llr_pack #(
      .DATA_BITS(DATA_BITS),
      .PILOT_INTERVAL(PILOT_INTERVAL)
  ) fields (
      .clk(clk),
      .clear(clear),
      .take_sync(take_sync),
      .active(active),
      .last_data_pos(last_data_pos),
      .pilot4(pilot4),
      .no_data_pilot(no_data_pilot),
      .decision_valid(decision_valid),
      .soft_i(soft_i),
      .soft_q(soft_q),
      .payload(payload),
      .pilot(pilot),
      .end_symbol(end_symbol),
      .payload_done(payload_done),
      .llr_valid(llr_valid),
      .llr_payload(llr_payload),
      .llr_first(llr_first),
      .llr_last(llr_last),
      .llr(llr)
  );

  always @(posedge clk) begin
    frame_start <= 0;
    if (clear) begin
      raw_owner <= 0;
      active <= 0;
    end else if (take_sync) begin
      sync_sample <= physical_sample;
      raw_owner <= raw_claim;
      prev_turn <= quarter_turn(sync_word[62], sync_word[63]);
      active <= 1;
      frame_start <= 1;
      odd_symbol <= 0;
    end else begin
      if (payload_done) active <= 0;
      if (active && decision_valid) begin
        odd_symbol <= !odd_symbol;
        prev_turn  <= pilot ? 2'd0 : quarter_turn(hard_q, hard_i);
        if (!pilot && end_symbol) last_sample <= physical_sample;
      end
    end
  end
endmodule
