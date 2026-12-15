// SPDX-License-Identifier: AGPL-3.0-only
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
