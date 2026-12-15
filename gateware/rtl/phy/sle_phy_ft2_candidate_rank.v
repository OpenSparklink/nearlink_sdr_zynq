// SPDX-License-Identifier: AGPL-3.0-only
// One eight-sample search window, ranked by component agreements. Use
// the midpoint for equal scores, including the flat eight-phase NRZ case.
module sle_phy_ft2_candidate_rank (
    input wire clk,
    clear,
    search_enable,
    require_preamble,
    input wire valid_score,
    pre_score,
    input wire [5:0] score,
    input wire [8:0] addr_score,
    input wire [9:0] tag_score,
    output wire center_valid,
    output wire [8:0] center_addr,
    output wire [9:0] center_tag
);
  localparam IDLE = 0, RANK = 1, CENTER = 2;
  reg [1:0] state;
  // A score of 48 selects at least 48 agreeing I/Q rails out of 62.
  // Only one peak from this window reaches CFO estimation and coherent Q.
  reg [2:0] offset, best_first, best_last;
  reg  [5:0] best_score;
  reg  [8:0] first_addr;
  reg  [9:0] first_tag;
  wire [3:0] mid = ({1'b0, best_first} + {1'b0, best_last} + 1'b1) >> 1;

  // CENTER uses the last registered comparison without adding a handoff clock.
  assign center_valid = state == CENTER;
  assign center_addr  = first_addr + mid;
  assign center_tag   = first_tag + mid;
  always @(posedge clk) begin
    if (clear) state <= IDLE;
    else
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
        CENTER:  state <= IDLE;
        default: state <= IDLE;
      endcase
  end
endmodule
