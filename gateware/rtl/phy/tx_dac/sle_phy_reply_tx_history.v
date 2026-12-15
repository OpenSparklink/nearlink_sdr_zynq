// SPDX-License-Identifier: AGPL-3.0-only
// Keep absolute TX horizons across arms and source-base changes. A rollback
// or missing absolute timestamp invalidates live history until reset.
module sle_phy_reply_tx_history #(
    parameter integer SELF_MASK_TAIL_PAIRS = -1,
    parameter integer OTHER_TX_ENABLE = 1
) (
    input wire clk,
    input wire rst,
    input wire new_arm,
    input wire arm_allow_self,
    input wire allow_self,
    input wire fast_clock,
    input wire abs_valid,
    input wire [31:0] abs_now32,
    input wire [31:0] source_base32,
    input wire tx_reply_take,
    input wire tx_other_take,
    output wire blocking_take,
    output wire unknown_block,
    output wire history_fault,
    output reg history_bad,
    output reg reply_seen,
    output reg [31:0] reply_hi32,
    output wire other_seen,
    output reg mask_active,
    output reg raw_blocked,
    output wire [31:0] relative_mask,
    output wire [31:0] relative_abs
);
  localparam [31:0] MASK_PAD  = SELF_MASK_TAIL_PAIRS < 0 ? 0 : SELF_MASK_TAIL_PAIRS + 8;
  localparam [31:0] AGE_FIRST = MASK_PAD + 32'd268435457;
  localparam [31:0] AGE_LAST  = MASK_PAD + 32'h7fffffff;
  wire other_take = OTHER_TX_ENABLE && tx_other_take;
  wire any_take = tx_reply_take || other_take;
  assign blocking_take = tx_reply_take || (other_take && !allow_self);

  reg history_live;
  reg [31:0] previous_abs;
  (* use_dsp = "yes" *) wire [31:0] take_hi;
  assign take_hi = abs_now32 + (fast_clock ? (MASK_PAD << 2) : MASK_PAD);
  // gap = (abs_now + pad) - old_hi. Its sign decides whether a take
  // extends the horizon. Aging compares the same gap with the translated
  // inclusive interval for signed(abs_now - old_hi) > 2^28.
  (* use_dsp = "yes" *) wire [31:0] reply_gap;
  assign reply_gap = take_hi - reply_hi32;
  function aged(input [31:0] gap, input fast);
    reg [31:0] lo, hi;
    begin
      lo   = fast ? (MASK_PAD << 2) + 32'd268435457 : AGE_FIRST;
      hi   = fast ? (MASK_PAD << 2) + 32'h7fffffff : AGE_LAST;
      aged = lo <= hi ? gap >= lo && gap <= hi : gap >= lo || gap <= hi;
    end
  endfunction
  (* use_dsp = "yes" *) wire [31:0] rollback_diff;
  assign rollback_diff = abs_now32 - previous_abs;
  assign history_fault = ((history_live || any_take) && !abs_valid) ||
                       (history_live && rollback_diff[31]);
  assign unknown_block = SELF_MASK_TAIL_PAIRS < 0 && (reply_seen || tx_reply_take ||
                        (!arm_allow_self && (other_seen || other_take)));

  always @(posedge clk) begin
    if (rst) begin
      reply_seen   <= 0;
      history_live <= 0;
      history_bad  <= 0;
    end else begin
      if (history_fault) history_bad <= 1;
      if (new_arm || any_take) history_live <= 1;
      if (tx_reply_take) begin
        reply_seen <= 1;
        if (!reply_seen || !reply_gap[31]) reply_hi32 <= take_hi;
      end else if (SELF_MASK_TAIL_PAIRS >= 0 && aged(reply_gap, fast_clock)) reply_seen <= 0;
    end
    previous_abs <= abs_now32;
  end

  wire bypass_other = new_arm ? arm_allow_self : allow_self;
  wire [31:0] mask_hi;
  // A shared DAC reports every take on tx_reply_take. Elide the independent
  // history at elaboration so its aging feedback cannot survive a tied-low input.
  if (OTHER_TX_ENABLE) begin : other_tx_history
    reg seen, latest_other;
    reg  [31:0] other_hi32;
    (* use_dsp = "yes" *)wire [31:0] other_gap;
    assign other_gap  = take_hi - other_hi32;
    assign other_seen = seen;
    wire use_other = !bypass_other && seen && (!reply_seen || latest_other);
    assign mask_hi = use_other ? other_hi32 : reply_hi32;
    always @(posedge clk) begin
      if (any_take) latest_other <= other_take;
      if (rst) seen <= 0;
      else if (other_take) begin
        seen <= 1;
        if (!seen || !other_gap[31]) other_hi32 <= take_hi;
      end else if (SELF_MASK_TAIL_PAIRS >= 0 && aged(other_gap, fast_clock)) seen <= 0;
    end
  end else begin : shared_tx_history
    assign other_seen = 1'b0;
    assign mask_hi = reply_hi32;
  end

  // Capture the bounds on the raw decoder verdict edge. The executor then
  // compares all lanes in native sample coordinates against the same mask.
  (* use_dsp = "yes" *) reg [31:0] relative_mask_q, relative_abs_q;
  always @(posedge clk) begin
    mask_active <= reply_seen || (!bypass_other && other_seen);
    raw_blocked <= tx_reply_take || (other_take && !bypass_other);
    relative_mask_q <= mask_hi - source_base32;
    relative_abs_q <= abs_now32 - source_base32;
  end
  assign relative_mask = relative_mask_q;
  assign relative_abs  = relative_abs_q;
endmodule
