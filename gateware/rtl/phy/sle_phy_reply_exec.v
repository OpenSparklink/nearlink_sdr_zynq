// SPDX-License-Identifier: AGPL-3.0-only
// Sample times are relative to a common origin and ordered within a signed
// half-range. The decoder registers verdicts; capture their domain in parallel.
module sle_phy_reply_exec #(
    parameter integer EPOCH_WIDTH = 16,
    parameter integer SELF_MASK_TAIL_PAIRS = -1,
    parameter integer RX_RESERVATIONS = 1,
    parameter integer TX_LMAC = 1,
    parameter integer MULTIRATE = 0,
    parameter integer FT2_ENABLE = 0,
    parameter integer LMAC_IDENTITY = 1,
    parameter integer OTHER_TX_ENABLE = 1
) (
    input wire ft2,
    ft2_pilot4,
    input wire [31:0] ft2_last_center,
    input wire [1:0] rate,
    input wire clk,
    input wire rst,
    input wire arm_load,
    input wire arm_cancel,
    input wire [EPOCH_WIDTH-1:0] arm_epoch,
    input wire [EPOCH_WIDTH-1:0] epoch,
    input wire epoch_valid,
    input wire now_valid,
    input wire abs_valid,
    input wire [31:0] now32,
    input wire [31:0] abs_now32,
    input wire [31:0] source_base32,
    input wire [31:0] arm_win_lo32,
    input wire [31:0] arm_win_hi32,
    input wire arm_mode_slot,
    input wire [15:0] arm_ifs,
    input wire [15:0] arm_slot,
    input wire [15:0] arm_pre,
    input wire signed [31:0] arm_comp,
    input wire arm_crc32,
    input wire arm_e,
    input wire arm_peer_nesn,
    input wire arm_allow_self,
    input wire [7:0] arm_tag,
    input wire tx_reply_busy,
    input wire tx_reply_take,
    input wire tx_other_take,
    input wire lmac_enable,
    input wire lmac_commit,
    input wire lmac_reply_nesn,
    input wire lmac_reply_bank,
    input wire [1:0] lmac_prepared_nesn,
    // Existing owner mailbox layout: epoch[63:0], token, sync[63:0], info.
    input wire [151:0] lmac_context,
    input wire [3:0] arm_token,
    input wire rx_retained_mode,
    input wire [1:0] rx_reservation_ok,
    input wire agg_hdr_valid,
    input wire [3:0] agg_hdr_lanes,
    input wire [3:0] agg_hdr_agree_lanes,
    input wire [3:0] agg_hdr_within24_lanes,
    input wire [31:0] agg_hdr_sync32,
    input wire [19:0] agg_hdr_info,
    input wire agg_body_valid,
    input wire [3:0] agg_body_ok_lanes,
    input wire [3:0] agg_body_fail_lanes,
    input wire [3:0] agg_body_trunc_lanes,
    input wire [23:0] agg_body_sync_low,
    input wire [23:0] agg_terminal_low,
    output reg [3:0] transport_publish_valid,
    output reg [23:0] transport_publish_allow,
    output reg fire_toggle,
    output reg fire_flip,
    output reg fire_bank,
    output reg [31:0] fire_time32,
    output reg [7:0] fire_tag,
    output reg [7:0] done_tag,
    output reg done_toggle,
    output reg [3:0] done_code,
    output reg [2:0] state,
    output reg [3:0] result,
    output reg [2:0] arm_error,
    output reg [31:0] last_anchor32,
    output reg [19:0] last_info,
    output reg signed [5:0] last_body_delta,
    output reg rx_failed,
    output reg rx_failure_crc,
    output reg [23:0] rx_failure_terminal_low,
    output wire rx_groups_drained
);
  localparam [2:0] IDLE = 0, ARMED = 1, TRACK = 2, DECIDE = 3, FIRED = 4, DONE = 5, WAIT_OWNER = 6;
  localparam [3:0] NONE=0, FLIP=1, BASE=2, MISMATCH=3, EXPIRED=4, CANCEL=5,
                   BAD_EPOCH=6, NO_TIME=7, ARM_REJECT=8;
  localparam [31:0] MASK_PAD = SELF_MASK_TAIL_PAIRS < 0 ? 0 : SELF_MASK_TAIL_PAIRS + 8;
  localparam [31:0] AGE_FIRST = MASK_PAD + 32'd268435457;
  localparam [31:0] AGE_LAST = MASK_PAD + 32'h7fffffff;
  reg [EPOCH_WIDTH-1:0] active_epoch;
  reg [31:0] origin, win_lo32, win_hi32, expire32;
  reg [7:0] tag;
  reg [3:0] token;
  reg owner_mode, retained, permission, allow_self, wide_crc, expected_sn, expected_nesn, slot_mode;
  reg [15:0] pre, ifs, slot;
  reg eight_sps, ft2_job;
  wire ft1_1m_16 = MULTIRATE && rate == 3;
  wire [31:0] ft1_symbol_samples = ft1_1m_16 ? 32'd16 : eight_sps ? 32'd8 : 32'd4;
  reg [17:0] ft2_end_offset;
  wire [7:0] ft2_symbol_samples = rate == 2 ? 8'd4 : rate == 1 ? 8'd8 : 8'd16;
  wire [7:0] ft2_filter_tail = rate == 2 ? 8'd40 : rate == 1 ? 8'd80 : 8'd160;
  reg [15:0] ft2_candidate_limit;
  // Samples from the first sync center through the final data symbol.
  // 255-byte 3/4 data occupies 1560 or 1824 symbols after sync.
  wire [11:0] ft2_symbol_span = ft2_pilot4 ? 1824 : 1560;
  reg [31:0] ft2_center_pipe, ft2_target;
  (* use_dsp = "no" *) reg [31:0] ft2_span_full;
  reg ft2_ends_seen, ft2_span_valid;
  always @(posedge clk) ft2_center_pipe <= ft2_last_center;
  (* use_dsp = "yes" *) reg [31:0] start_adjust;
  (* use_dsp = "yes" *) reg [31:0] group_start, release_base;
  wire active_job = state == TRACK || state == DECIDE || state == WAIT_OWNER;
  wire context_open = state == ARMED || active_job;
  wire publication_open = state == ARMED || state == TRACK || state == DECIDE;
  wire live_epoch = epoch_valid && active_epoch == epoch && origin == source_base32;
  wire other_take = OTHER_TX_ENABLE && tx_other_take;
  wire any_take = tx_reply_take || other_take;
  wire blocking_take = tx_reply_take || (other_take && !allow_self);

  reg reply_seen, history_live, history_bad;
  wire other_seen;
  reg [31:0] reply_hi32, previous_abs;
  (* use_dsp = "yes" *) wire [31:0] take_hi;
  wire fast_clock = MULTIRATE && (|rate || (FT2_ENABLE && ft2));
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
  wire history_fault = ((history_live || any_take) && !abs_valid) ||
                       (history_live && rollback_diff[31]);
  wire unknown_block = SELF_MASK_TAIL_PAIRS < 0 && (reply_seen || tx_reply_take ||
                        (!arm_allow_self && (other_seen || other_take)));
  (* use_dsp = "yes" *) wire [31:0] bad_window_diff;
  assign bad_window_diff = arm_win_hi32 - arm_win_lo32;
  wire [2:0] load_error = active_job || tx_reply_busy ? 4 :
                         arm_mode_slot && arm_slot == 0 ? 1 :
                         bad_window_diff[31] ? 2 :
                         !epoch_valid || !now_valid || !abs_valid || epoch != arm_epoch ||
                         arm_epoch == 0 || history_bad || history_fault ? 3 :
                         unknown_block ? 5 : 0;
  wire new_arm = arm_load && !arm_cancel && load_error == 0;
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

  // Bound a signed modular difference for comparisons with the four small
  // offsets from the beat leader. In particular, a window can bisect a beat.
  function [8:0] boundary(input [31:0] delta, input scaled);
    boundary = scaled ? {!delta[31] && |delta[30:7], !delta[31], delta[6:0]} :
                        {!delta[31] && |delta[30:5], !delta[31], 2'b0, delta[4:0]};
  endfunction

  function [31:0] native_offset(input signed [5:0] offset, input scaled);
    native_offset = scaled ? {{24{offset[5]}}, offset, 2'b0} : {{26{offset[5]}}, offset};
  endfunction
  reg event_valid;
  always @(posedge clk) begin
    event_valid <= new_arm || live_epoch;
  end
  wire same_domain = event_valid && live_epoch;
  // Bin alignment and packed lane tags use discriminator samples. Keep the
  // window and mask comparisons in native samples, including fractional bins.
  wire [31:0] group_tag = ft1_1m_16 ? {2'b0, agg_hdr_sync32[31:2]} : agg_hdr_sync32;
  (* use_dsp = "yes" *) wire [31:0] neg_bin;
  assign neg_bin = (group_tag[3] ? 32'd0 : ft1_1m_16 ? 32'd64 : 32'd16) -
                  (ft1_1m_16 ? {agg_hdr_sync32[31:6], 6'b0} : {agg_hdr_sync32[31:4], 4'b0});
  wire [4:0] rotation = {group_tag[4] ^ !group_tag[3], 4'b0};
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
  reg mask_active, raw_blocked;
  (* use_dsp = "yes" *) reg [31:0] relative_mask, relative_abs;
  reg [31:0] event_now;
  // Cross the same raw verdict edge as the decoder. Capturing the bounds in
  // source coordinates leaves only one wide subtract per bound after the mux.
  always @(posedge clk) begin
    mask_active <= reply_seen || (!bypass_other && other_seen);
    raw_blocked <= tx_reply_take || (other_take && !bypass_other);
    relative_mask <= mask_hi - source_base32;
    relative_abs <= abs_now32 - source_base32;
    event_now <= now32;
  end
  (* use_dsp = "yes" *) wire [31:0] lower_diff, upper_diff, mask_diff, now_diff, abs_diff;
  assign lower_diff = win_lo32 + neg_bin;
  assign upper_diff = win_hi32 + neg_bin;
  assign mask_diff  = relative_mask + neg_bin;
  assign now_diff   = event_now + neg_bin;
  assign abs_diff   = relative_abs + neg_bin;
  wire [8:0] lower = boundary(lower_diff, ft1_1m_16);
  wire [8:0] upper = boundary(upper_diff, ft1_1m_16);
  wire [8:0] prefix = boundary(mask_diff, ft1_1m_16);
  wire [8:0] relative_now = boundary(now_diff, ft1_1m_16);
  wire [8:0] absolute_now = boundary(abs_diff, ft1_1m_16);
  wire [3:0] qualified;
  genvar lane;
  generate
    for (lane = 0; lane < 4; lane = lane + 1) begin : eligibility
      wire [4:0] tag_in_bin = agg_body_sync_low[lane*6+:5] ^ rotation;
      wire [8:0] position = ft1_1m_16 ? {2'b01, tag_in_bin, 2'b0} : {4'b0100, tag_in_bin};
      assign qualified[lane] = agg_hdr_agree_lanes[lane] && position >= lower &&
                                position <= upper && position <= relative_now && position <= absolute_now &&
                                (!mask_active || (SELF_MASK_TAIL_PAIRS >= 0 && position > prefix));
    end
  endgenerate

  reg [3:0] heads, eligible, span_lanes, passes, failures, truncs;
  reg [19:0] header;
  reg [31:0] sync32;
  reg [23:0] low, terminal;
  reg scoped_beat, domain_beat, suppressed;
  wire usable = same_domain && !raw_blocked && now_valid && abs_valid && !history_bad &&
                !history_fault && !blocking_take && (agg_hdr_info[2] == (agg_hdr_info[19:9] == 0));
  always @(posedge clk) begin
    heads <= !rst && agg_hdr_valid ? agg_hdr_lanes : 0;
    eligible <= !rst && agg_hdr_valid && usable && !arm_load && !arm_cancel ? qualified : 0;
    passes <= !rst && agg_body_valid ? agg_body_ok_lanes : 0;
    failures <= !rst && agg_body_valid ? agg_body_fail_lanes : 0;
    truncs <= !rst && agg_body_valid ? agg_body_trunc_lanes : 0;
    span_lanes <= agg_hdr_within24_lanes;
    low <= agg_body_sync_low;
    terminal <= agg_terminal_low;
    sync32 <= agg_hdr_sync32;
    header <= agg_hdr_info;
    domain_beat <= same_domain;
    scoped_beat <= publication_open || new_arm;
    suppressed <= arm_cancel || arm_load || blocking_take || history_fault || history_bad || !same_domain;
  end

  function [1:0] first_lane(input [3:0] mask);
    first_lane = mask[0] ? 0 : mask[1] ? 1 : mask[2] ? 2 : 3;
  endfunction
  reg [31:0] first_sync32;
  reg [19:0] group_info;
  reg signed [4:0] earliest, earliest_pass;
  reg [3:0] tracked, finished, passed, members, scoped, seen;
  reg group_valid, had_publication, crc_failed, mismatch_snapshot, mask_changed;
  reg done_pending;
  reg [7:0] pending_tag;
  reg [3:0] pending_code;
  reg [15:0] group_seq;
  wire accepted_beat = !arm_load && !arm_cancel && !suppressed && live_epoch && now_valid &&
                       !history_bad && !history_fault && !blocking_take && !mask_changed;
  (* use_dsp = "yes" *) wire [31:0] expired_diff;
  assign expired_diff = expire32 - now32;
  wire armed_head = state == ARMED && accepted_beat && |eligible && !expired_diff[31];
  wire claim = armed_head && (owner_mode || header[4] == expected_nesn);
  wire [1:0] head_index = first_lane(|eligible ? eligible : heads);
  wire [5:0] leader_low = ft1_1m_16 ? sync32[7:2] : sync32[5:0];
  wire [5:0] first_low = ft1_1m_16 ? first_sync32[7:2] : first_sync32[5:0];
  wire signed [5:0] head_offset = low[head_index*6+:6] - leader_low;
  (* use_dsp = "yes" *) wire [31:0] claim_sync;
  assign claim_sync = sync32 + native_offset(head_offset, ft1_1m_16);
  wire [5:0] reference_low = state == ARMED ? low[head_index*6+:6] : first_low;
  (* use_dsp = "yes" *) wire signed [31:0] beat_distance;
  assign beat_distance = sync32 - first_sync32;
  // A peer within eight discriminator samples of both leaders bounds their separation.
  wire signed [31:0] overlap_span = ft1_1m_16 ? 32'sd64 : 32'sd16;
  wire overlap = beat_distance >= -overlap_span && beat_distance <= overlap_span;
  wire [3:0] in_group;
  generate
    for (lane = 0; lane < 4; lane = lane + 1) begin : association
      wire signed [5:0] delta = low[lane*6+:6] - reference_low;
      assign in_group[lane] = delta >= -6'sd8 && delta <= 6'sd8 && span_lanes[lane] &&
                              (state == ARMED || overlap);
    end
  endgenerate
  wire [3:0] joining = (claim || (state == TRACK && accepted_beat && header == group_info)) ?
                        eligible & in_group & (state == ARMED ? 4'hf : ~tracked) : 0;
  wire [3:0] claimed = claim ? in_group : 0;
  wire [3:0] revoke = claimed & seen & ~scoped;
  wire [3:0] head_scope = {4{scoped_beat || publication_open || new_arm}} |
                           (in_group & {4{domain_beat && group_valid}});
  wire [3:0] scoped_now = (heads & head_scope) | (~heads & (scoped | claimed));
  // A real parser can deliver only one terminal per accepted header. A new
  // header on that bank replaces its membership before a co-pulsed empty seal.
  wire [3:0] member_now = joining | (~heads & members);
  wire [3:0] associated = accepted_beat && (claim || state == TRACK) ? member_now & ~finished : 0;
  wire [3:0] good = associated & passes;
  wire [3:0] ends = associated & (passes | failures | truncs);
  always @(posedge clk) begin
    if (rst) begin
      transport_publish_valid <= 0;
      transport_publish_allow <= 0;
      scoped <= 0;
      seen <= 0;
      members <= 0;
      group_seq <= 16'd1;
      had_publication <= 0;
      group_valid <= 0;
    end else begin
      transport_publish_valid <= passes | revoke;
      transport_publish_allow <= {group_seq, scoped_now, (passes & ~scoped_now) | good};
      scoped <= scoped_now;
      seen <= seen | heads;
      members <= new_arm || arm_cancel ? 0 : member_now;
      // Advance at ARM only if the preceding group returned a record.
      // Missed or cancelled arms cannot recycle a stalled retirement key.
      if (new_arm) begin
        if (had_publication) group_seq <= group_seq + 1'b1;
        group_valid <= 0;
        had_publication <= 0;
      end else begin
        if (state == ARMED && |heads) group_valid <= 1;
        if (|good) had_publication <= 1;
      end
    end
  end

  reg [19:0] joined_low;
  reg [1:0] scan_lane;
  reg calculating;
  wire signed [4:0] scan_offset = joined_low[scan_lane*5+:5] - first_low[4:0];
  generate
    for (lane = 0; lane < 4; lane = lane + 1) begin : remember_header
      always @(posedge clk) if (joining[lane]) joined_low[lane*5+:5] <= low[lane*6+:5];
    end
  endgenerate
  (* use_dsp = "yes" *) reg [31:0] end_limit32;
  (* use_dsp = "yes" *) reg [18:0] total;
  // Even the last slot step after a full 11-bit length fits in 19 bits.
  (* use_dsp = "yes" *) reg [18:0] acc;
  wire [11:0] words = header[2] ? 12'd8 : {1'b0, header[19:9]} + (wide_crc ? 12'd12 : 12'd11);
  wire [11:0] end_words = header[2] ? 12'd8 : {1'b0, header[19:9]} + (wide_crc ? 12'd13 : 12'd12);
  wire [18:0] duration = ft1_1m_16 ? {words, 7'b0} :
                         eight_sps ? {1'b0, words, 6'b0} : {2'b0, words, 5'b0};
  wire [18:0] end_span = ft1_1m_16 ? {end_words, 7'b0} :
                         eight_sps ? {1'b0, end_words, 6'b0} : {2'b0, end_words, 5'b0};
  wire ft2_slot = FT2_ENABLE && ft2_job && slot_mode;
  wire [17:0] ft2_span = ft2_span_full[17:0];
  wire rounded = !slot_mode || (ft2_slot ? ft2_span_valid && acc >= {1'b0, ft2_span} :
                                acc >= total);
  (* use_dsp = "yes" *) wire [31:0] anchor32;
  assign anchor32 = first_sync32 + native_offset({earliest[4], earliest}, ft1_1m_16);
  (* use_dsp = "yes" *) wire [31:0] ft1_target;
  assign ft1_target = release_base + native_offset({earliest[4], earliest}, ft1_1m_16);
  wire [31:0] t_cand32 = FT2_ENABLE && ft2_job ? (slot_mode ? release_base : ft2_target) : ft1_target;
  always @(posedge clk) begin
    group_start  <= first_sync32 + start_adjust;
    release_base <= group_start + (slot_mode ? acc : total);
  end
  (* use_dsp = "yes" *) wire [31:0] ahead;
  assign ahead = t_cand32 - now32;
  wire t_ok = ahead != 0 && ahead <= 32'd65536;
  wire pending_beat = agg_hdr_valid || agg_body_valid || |heads || |passes || |failures || |truncs;
  assign rx_groups_drained = !active_job && !arm_load && !pending_beat && !(|transport_publish_valid) && !rx_failed && !done_pending;
  wire all_done = (tracked & ~finished) == 0;
  // Even when every empty body co-pulsed, later header phases can join.
  (* use_dsp = "yes" *) wire [31:0] past_end_diff;
  assign past_end_diff = end_limit32 - now32;
  // At 2 Msym/s a Polar result can follow the end of ADC input. Use
  // the real CRC verdict and its pinned air timestamp, never decoder time.
  wire close_group = FT2_ENABLE && ft2_job ? (all_done || (now_valid && past_end_diff[31])) : (now_valid && past_end_diff[31]) || (all_done && !group_info[2]);
  reg owner_decided, owner_bank, owner_flip;
  (* use_dsp = "yes" *) wire signed [31:0] owner_delta;
  assign owner_delta = lmac_context[51:20] - first_sync32;
  wire signed [31:0] owner_span = ft1_1m_16 ? 32'sd32 : 32'sd8;
  wire owner_match = !LMAC_IDENTITY || (lmac_context[88 +: EPOCH_WIDTH] == active_epoch &&
                     lmac_context[87:84] == token && lmac_context[19:0] == group_info &&
                     owner_delta >= -owner_span && owner_delta <= owner_span);
  wire commit = active_job && owner_mode && lmac_commit && owner_match;
  (* use_dsp = "yes" *) wire [31:0] too_late_diff;
  assign too_late_diff = now32 - fire_time32;
  wire flip_now = lmac_reply_nesn ^ lmac_prepared_nesn[lmac_reply_bank];
  wire flip = |passed && !group_info[2] && group_info[3] == expected_sn && permission;

  task finish_job(input [3:0] code);
    begin
      state <= DONE;
      result <= code;
      pending_tag <= tag;
      pending_code <= code;
      done_pending <= 1;
    end
  endtask

  always @(posedge clk) begin
    done_pending <= 0;
    if (done_pending) begin
      done_toggle <= ~done_toggle;
      done_tag <= pending_tag;
      done_code <= pending_code;
    end
    rx_failed <= 0;
    mismatch_snapshot <= 0;
    if (mismatch_snapshot) begin
      last_info <= group_info;
      last_anchor32 <= anchor32;
      last_body_delta <= 0;
    end
    if (rst) begin
      mask_changed <= 0;
      state <= IDLE;
      result <= NONE;
      arm_error <= 0;
      fire_toggle <= 0;
      fire_flip <= 0;
      fire_bank <= 0;
      fire_time32 <= 0;
      done_toggle <= 0;
      done_code <= NONE;
      done_tag <= 0;
      fire_tag <= 0;
      last_anchor32 <= 0;
      last_info <= 0;
      last_body_delta <= 0;
      rx_failure_crc <= 0;
      rx_failure_terminal_low <= 0;
      tag <= 0;
    end else begin
      if (active_job && blocking_take) mask_changed <= 1;
      if (commit) begin
        owner_decided <= 1;
        owner_bank <= lmac_reply_bank;
        owner_flip <= flip_now;
      end
      if (arm_cancel) begin
        if (state != FIRED) finish_job(CANCEL);
      end else if (new_arm) begin
        mask_changed <= 0;
        state <= ARMED;
        result <= NONE;
        arm_error <= 0;
        active_epoch <= arm_epoch;
        origin <= source_base32;
        win_lo32 <= arm_win_lo32;
        win_hi32 <= arm_win_hi32;
        expire32 <= arm_win_hi32 + (ft1_1m_16 ? 32'd4096 : MULTIRATE && rate == 1 ? 32'd2048 : 32'd1024);
        tag <= arm_tag;
        token <= arm_token;
        pre <= arm_pre;
        ft2_job <= FT2_ENABLE && ft2;
        ft2_ends_seen <= 0;
        ft2_span_valid <= 0;
        // For slot rounding, measure the peer from its first preamble symbol
        // through one symbol past the final symbol center, then add the IFS.
        // Only the legacy raw-DAC target uses the RRC tail.
        ft2_end_offset <= {2'b0, arm_ifs} + (arm_mode_slot ?
                          {2'b0, arm_pre} + ft2_symbol_samples : ft2_filter_tail);
        ft2_candidate_limit <= (rate == 2 ? {2'b0, ft2_symbol_span, 2'b0} :
                                rate == 1 ? {1'b0, ft2_symbol_span, 3'b0} :
                                            {ft2_symbol_span, 4'b0}) + 16'd2168;
        eight_sps <= MULTIRATE && rate == 1;
        ifs <= arm_ifs;
        start_adjust <= arm_comp - {16'd0, arm_pre};
        slot <= arm_slot;
        slot_mode <= arm_mode_slot;
        wide_crc <= arm_crc32;
        expected_sn <= arm_e;
        expected_nesn <= arm_peer_nesn;
        allow_self <= arm_allow_self;
        owner_mode <= TX_LMAC && lmac_enable;
        owner_decided <= 0;
        retained <= RX_RESERVATIONS && rx_retained_mode;
        permission <= !RX_RESERVATIONS || !rx_retained_mode || rx_reservation_ok[0];
        tracked <= 0;
        finished <= 0;
        passed <= 0;
        crc_failed <= 0;
      end else if (arm_load) begin
        arm_error <= load_error;
        done_pending <= 1;
        pending_tag <= arm_tag;
        pending_code <= ARM_REJECT;
        if (!active_job) begin
          state  <= DONE;
          result <= ARM_REJECT;
        end
      end else if (context_open && !live_epoch) finish_job(BAD_EPOCH);
      else if (active_job && (history_bad || history_fault || blocking_take || mask_changed))
        finish_job(NO_TIME);
      else begin
        if (|ends) begin
          if (FT2_ENABLE && ft2_job) begin
            ft2_target <= ft2_center_pipe + {14'd0, ft2_end_offset};
            if (ft2_slot) ft2_ends_seen <= 1;
          end
          finished <= finished | ends;
          passed <= passed | good;
          rx_failure_terminal_low <= terminal;
          if (|(ends & failures)) crc_failed <= 1;
        end
        if (|joining) tracked <= tracked | joining;
        case (state)
          ARMED: begin
            if (|heads) first_sync32 <= claim_sync;
            if (!now_valid || expired_diff[31]) finish_job(EXPIRED);
            else if (armed_head && !claim) begin
              earliest <= 0;
              group_info <= header;
              mismatch_snapshot <= 1;
              finish_job(MISMATCH);
            end else if (claim) begin
              group_info <= header;
              // 255-wire-octet maximum plus the IFS bounds a truncated candidate.
              end_limit32 <= FT2_ENABLE && ft2_job ? claim_sync + {16'd0,ft2_candidate_limit} :
                             claim_sync + end_span + (header[2] ? ft1_symbol_samples : 0);
              total <= {3'b0, pre} + duration + {3'b0, ifs};
              acc <= 0;
              state <= TRACK;
            end
          end
          TRACK: begin
            if (ft2_slot && ft2_ends_seen && !ft2_span_valid) begin
              ft2_span_full  <= ft2_target - first_sync32;
              ft2_span_valid <= 1;
            end
            if (ft2_slot && ((ft2_span_valid && |ft2_span_full[31:18]) ||
                (!ft2_ends_seen && close_group && !pending_beat)))
              finish_job(NO_TIME);
            else if (rounded && close_group && !pending_beat) begin
              earliest <= 0;
              earliest_pass <= 5'sd9;
              scan_lane <= 0;
              calculating <= 0;
              state <= DECIDE;
            end else if (!rounded && (!ft2_slot || ft2_span_valid)) acc <= acc + slot;
          end
          DECIDE:
          if (!calculating) begin
            if (tracked[scan_lane] && scan_offset < earliest) earliest <= scan_offset;
            if (passed[scan_lane] && scan_offset < earliest_pass) earliest_pass <= scan_offset;
            scan_lane   <= scan_lane + 1'b1;
            calculating <= &scan_lane;
          end else begin
            last_anchor32 <= anchor32;
            last_info <= group_info;
            last_body_delta <= |passed ? earliest_pass - earliest : 0;
            if (retained && passed == 0 && |finished) begin
              rx_failed <= 1;
              rx_failure_crc <= crc_failed;
            end
            if (!now_valid || !t_ok || (FT2_ENABLE && ft2_job && passed == 0)) finish_job(NO_TIME);
            else begin
              fire_time32 <= t_cand32;
              fire_tag <= tag;
              result <= flip ? FLIP : BASE;
              if (owner_mode && !owner_decided && !commit) state <= WAIT_OWNER;
              else begin
                fire_bank <= owner_mode && (commit ? lmac_reply_bank : owner_bank);
                fire_flip <= owner_mode ? (commit ? flip_now : owner_flip) : flip;
                fire_toggle <= ~fire_toggle;
                state <= FIRED;
              end
            end
          end
          WAIT_OWNER: begin
            if (!now_valid || !too_late_diff[31]) finish_job(NO_TIME);
            else if (commit || owner_decided) begin
              fire_bank <= commit ? lmac_reply_bank : owner_bank;
              fire_flip <= commit ? flip_now : owner_flip;
              fire_toggle <= ~fire_toggle;
              state <= FIRED;
            end
          end
          default: ;
        endcase
      end
    end
  end
endmodule
