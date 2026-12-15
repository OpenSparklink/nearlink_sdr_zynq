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
