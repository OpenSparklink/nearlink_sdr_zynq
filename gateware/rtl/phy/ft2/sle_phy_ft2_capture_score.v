// SPDX-License-Identifier: AGPL-3.0-only
// The address and sample tag follow the same enables as the differential votes.
module sle_phy_ft2_capture_score (
    input wire clk,
    clear,
    f_valid,
    input wire signed [15:0] fi,
    fq,
    input wire [9:0] ftag,
    input wire [8:0] write_addr,
    input wire [30:0] ref_r,
    ref_i,
    output reg valid_score,
    pre_score,
    output reg [5:0] score,
    output reg [8:0] addr_score,
    output reg [9:0] tag_score
);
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
  reg pre_group;
  reg [8:0] addr_p, addr_d, addr_group;
  reg [9:0] tag_p, tag_d, tag_group;
  reg valid_p, valid_d, valid_group;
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
  always @(posedge clk)
    if (valid_group)
      score<=group_score[0]+group_score[1]+group_score[2]+group_score[3]
        +group_score[4]+group_score[5]+group_score[6]+group_score[7];
endmodule
