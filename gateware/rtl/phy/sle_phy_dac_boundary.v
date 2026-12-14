// SPDX-License-Identifier: AGPL-3.0-only
// Fixed ant 2R2T, TX1 I/Q only. Clock rate is an external frozen profile;
// the stream unit checks the request cadence, not an absolute RF frequency.
module sle_phy_dac_boundary (
    input wire dac_clk,
    input wire resetn,
    input wire raw_reset,
    input wire [3:0] enable_mask,
    input wire valid_i,
    input wire valid_q,
    input wire signed [15:0] stream_i,
    input wire signed [15:0] stream_q,
    input wire stream_take,
    input wire stream_active,
    output wire tick,
    output wire profile_ok,
    output wire signed [15:0] dac_i,
    output wire signed [15:0] dac_q,
    output wire underflow
);
  assign tick = valid_i && valid_q;
  assign profile_ok = !raw_reset && enable_mask == 4'b0011 && valid_i == valid_q;
  // Report an actual requested, active sample that could not be supplied.
  // Intentional idle/cancel does not become a fabricated underrun.
  assign underflow = stream_active && tick && !stream_take;
  sle_phy_dac_hold held_word (
      .dac_clk(dac_clk),
      .resetn(resetn),
      .active(stream_active),
      .profile_ok(profile_ok),
      .take(stream_take),
      .s_i(stream_i),
      .s_q(stream_q),
      .dac_i(dac_i),
      .dac_q(dac_q)
  );
endmodule
