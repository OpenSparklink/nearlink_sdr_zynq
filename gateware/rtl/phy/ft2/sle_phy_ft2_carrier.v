// SPDX-License-Identifier: AGPL-3.0-only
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
