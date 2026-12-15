// SPDX-License-Identifier: AGPL-3.0-only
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
