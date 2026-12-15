// SPDX-License-Identifier: AGPL-3.0-only
// Four runtime A1/A2 candidates; scoped reply groups retire after one winner.
// Input: one hard decision per native sample, distributed to four symbol phases.
// Descriptor stable until ready. See verification/fpga/phy/frame_rx/CONTRACT.md.
// Optional source-owner release discards all lane candidates without replacing
// the installed PHY configuration or sample/segment history. The caller must
// first close the old receive window, drain its consumers and preserve required
// wire data elsewhere. No next promised sync may overlap this release edge.
// It is not RF-tail clearance or permission to rearm a radio operation.
module sle_phy_frame_rx #(
    parameter STREAM_RELEASE = 0,
    parameter REPLY_ADMISSION = 0,
    parameter RX_RESERVATIONS = 0,
    parameter SINGLE_TRACK = 0,
    parameter PAYLOAD_READ_CLOCK = 0,
    parameter FRAME_LEASE = 0,
    parameter GROUP_AGGREGATE = 0,
    parameter MULTIRATE = 0
) (
    input wire clk,
    // Qualified by the external processing lease, never by raw source full.
    // Config/cancel/release must wait for that lease's source-side return.
    input wire rd_clk,
    input wire payload_rd_en,
    input wire [1:0] payload_rd_phase,
    // Source-clock lease pins a selected bank even if its verdict is revoked.
    input wire [3:0] payload_hold,
    input wire admission,
    output wire groups_drained,
    input wire rst,
    input wire cancel,
    input wire cfg_load,
    input wire [1:0] cfg_rate,
    input wire cfg_factory,
    output wire eight_sps,
    output wire access16,
    input wire [6:0] cfg_seed,
    input wire cfg_connect,
    input wire [23:0] cfg_lid,
    input wire cfg_crc32,
    input wire [31:0] cfg_crc_init,
    output wire cfg_busy,
    output wire cfg_valid,
    output wire cfg_reject,
    output wire [2:0] cfg_error,
    output wire [31:0] cfg_reject_count,
    input wire s_valid,
    output wire s_ready,
    input wire s_bit,
    input wire s_discontinuity,
    input wire factory_carrier_onset,
    input wire [63:0] s_sample,
    // SINGLE_TRACK only: symbol tags may advance by 3..5 samples; the
    // front-end owns raw IQ continuity and qualified soft-sync detection.
    input wire [63:0] source_now,
    input wire soft_sync,
    input wire [63:0] soft_sync_sample,
    output wire [31:0] cfg_sync_word,
    output wire candidate_held,
    output wire symbol_stop,
    output wire frame_valid,
    input wire frame_ready,
    output wire frame_connect,
    output wire frame_crc32,
    output wire [10:0] frame_length,
    output wire [19:0] frame_info,
    output wire [63:0] frame_sample,
    output wire [1:0] frame_phase,
    output wire [63:0] frame_segment,
    input wire [10:0] rd_addr,
    output wire [7:0] rd_data,
    output reg [31:0] crc12_fail_count,
    output reg [31:0] crc24_fail_count,
    output reg [31:0] crc32_fail_count,
    output reg [31:0] unsupported_count,
    output reg [31:0] overflow_count,
    output reg [31:0] gap_count,
    // Unarbitrated per-lane verdict pulses with that lane's info/sync tag.
    // Lane g occupies bits [g*20+:20] and [g*64+:64]. See frame_rx/CONTRACT.md.
    output wire [3:0] ev_header_ok,
    output wire [3:0] ev_body_ok,
    output wire [3:0] ev_body_fail,
    output wire [3:0] ev_truncated,
    output wire [79:0] ev_info,
    output wire [255:0] ev_sync,
    output wire [255:0] ev_segment,
    output wire [255:0] ev_last,
    output wire [127:0] ev_progress,
    output wire [63:0] ev_terminal,
    output wire [3:0] tap_payload,
    output wire [3:0] tap_crc,
    output wire [3:0] tap_plain,
    output wire [3:0] tap_byte_valid,
    output wire [31:0] tap_byte_data,
    output wire [43:0] tap_byte_index,
    input wire stream_release,
    // Low bits are per-lane allow and scope flags, followed by the group identity.
    input wire [3:0] reply_publish_valid,
    input wire [199:0] reply_publish_allow,
    input wire [3:0] transport_publish_valid,
    input wire [23:0] transport_publish_allow,
    output wire agg_hdr_valid,
    output wire [3:0] agg_hdr_lanes,
    output wire [3:0] agg_hdr_agree_lanes,
    output wire [3:0] agg_hdr_within24_lanes,
    output wire [31:0] agg_hdr_sync32,
    output wire [19:0] agg_hdr_info,
    output wire agg_body_valid,
    output wire [3:0] agg_body_ok_lanes,
    output wire [3:0] agg_body_fail_lanes,
    output wire [3:0] agg_body_trunc_lanes,
    output wire [31:0] agg_body_sync32,
    output wire [19:0] agg_body_info,
    // Four six-bit sync tags in discriminator samples at rate 3.
    output wire [23:0] agg_body_sync_low,
    output wire [23:0] agg_terminal_low
);
  wire active;
  wire [6:0] seed;
  wire connect_mode, crc32_mode;
  wire [31:0] sync_word, crc_init;
  sle_phy_ft1_rx_config #(
      .MULTIRATE(MULTIRATE),
      .SINGLE_TRACK(SINGLE_TRACK)
  ) configuration (
      .clk(clk),
      .rst(rst),
      .cancel(cancel),
      .cfg_load(cfg_load),
      .cfg_rate(cfg_rate),
      .cfg_factory(cfg_factory),
      .cfg_seed(cfg_seed),
      .cfg_connect(cfg_connect),
      .cfg_lid(cfg_lid),
      .cfg_crc32(cfg_crc32),
      .cfg_crc_init(cfg_crc_init),
      .cfg_busy(cfg_busy),
      .cfg_reject(cfg_reject),
      .cfg_error(cfg_error),
      .cfg_reject_count(cfg_reject_count),
      .active(active),
      .seed(seed),
      .connect_mode(connect_mode),
      .crc32_mode(crc32_mode),
      .crc_init(crc_init),
      .sync_word(sync_word),
      .eight_sps(eight_sps),
      .access16(access16)
  );

  wire [63:0] native_sample = access16 ? {s_sample[61:0], 2'b0} : s_sample;
  wire [1:0] sample_phase = eight_sps ? s_sample[2:1] : s_sample[1:0];
  wire phase_strobe = !eight_sps || !s_sample[0];
  assign cfg_sync_word = sync_word;
  assign frame_connect = connect_mode;
  assign frame_crc32   = crc32_mode;
  reg have_sample;
  // Precompute continuity at the same edge that used to store last_sample.
  // The live gap/header path now only compares; it never waits for a carry.
  // Keep wrap separate: max -> 0 remains a gap, not a consecutive sample.
  reg [63:0] expected_sample;
  reg sample_wrap;
  reg [63:0] segment;
  wire selected_valid;
  wire [1:0] selected;
  reg [1:0] read_selected;
  wire control = rst || cancel || cfg_load;
  wire release_lanes = STREAM_RELEASE ? stream_release : 1'b0;
  assign cfg_valid = active && !control;
  assign s_ready   = active && !control;
  wire take = s_valid && s_ready;
  wire discontinuous_tag = GROUP_AGGREGATE ? s_sample[31:0] != expected_sample[31:0] :
                           sample_wrap || s_sample != expected_sample;
  wire gap = SINGLE_TRACK ? (!control && s_discontinuity) :
        take && (s_discontinuity || (have_sample && discontinuous_tag));
  wire [3:0] full, fail12, fail24, fail32, unsupported, overflow;
  // SINGLE_TRACK uses two alternating frame banks. One decoded stream;
  // a sealed long frame can drain while the next bank receives a new frame.
  assign candidate_held = SINGLE_TRACK ? &full[1:0] : |full;
  reg  track_lane;
  wire free_lane = full[0];
  always @(posedge clk) begin
    if (control || release_lanes) track_lane <= 0;
    else if (SINGLE_TRACK && soft_sync && !candidate_held) track_lane <= free_lane;
  end
  assign symbol_stop = |(fail12 | fail24 | fail32 | unsupported | ev_body_ok);
  wire [3:0] lane_drained;
  wire [10:0] lengths[0:3];
  wire [19:0] infos[0:3];
  wire [63:0] samples[0:3];
  wire [63:0] segments[0:3];
  assign frame_phase = selected;
  assign frame_length = lengths[selected];
  assign frame_info = infos[selected];
  assign frame_sample = samples[selected];
  assign frame_segment = segments[selected];
  // Each symbol edge updates one phase. Mux its context before decoding the
  // bit so the sync comparison, whitening, CRCs and counters are shared.
  localparam [2:0] SEARCH = 0, HEADER = 1, HEADER_CRC = 2, PAYLOAD = 3, BODY_CRC = 4;
  wire [1:0] bit_lane = SINGLE_TRACK ? {1'b0, track_lane} : sample_phase;
  wire active_bit_valid = take && (SINGLE_TRACK || phase_strobe);
  wire clear = control || release_lanes;
  wire [2:0] states[0:3];
  wire [31:0] sync_shifts[0:3];
  wire [5:0] sync_counts[0:3];
  wire [4:0] bit_counts[0:3];
  wire [10:0] byte_indices[0:3];
  wire [7:0] byte_shifts[0:3];
  wire [6:0] whiteners[0:3];
  wire [11:0] crc12s[0:3];
  wire [31:0] body_crcs[0:3];
  wire [3:0] crc_bad;
  wire [2:0] state = states[bit_lane];
  wire [5:0] sync_count = sync_counts[bit_lane];
  wire [4:0] bit_count = bit_counts[bit_lane];
  wire [10:0] byte_index = byte_indices[bit_lane];
  wire [10:0] length = lengths[bit_lane];
  wire [19:0] info = infos[bit_lane];
  wire [6:0] white = whiteners[bit_lane];
  wire [11:0] crc12 = crc12s[bit_lane];
  wire [31:0] body_crc = body_crcs[bit_lane];
  wire [31:0] sync_next = {s_bit, sync_shifts[bit_lane][31:1]};
  wire sync_match = sync_count >= 31 && sync_next == sync_word;
  wire plain = s_bit ^ white[6];
  wire [6:0] white_next = {white[5:0], 1'b0} ^ (white[6] ? 7'h11 : 7'h00);
  wire [11:0] crc12_shift = {crc12[10:0], 1'b0};
  wire [11:0] crc12_next = crc12_shift ^ ((crc12[11] ^ plain) ? 12'h80f : 12'd0);
  wire body_msb = crc32_mode ? body_crc[31] : body_crc[23];
  wire [31:0] body_shift = crc32_mode ? {body_crc[30:0], 1'b0} : {8'd0, body_crc[22:0], 1'b0};
  wire [31:0] body_next = body_shift ^
      ((body_msb ^ plain) ? (crc32_mode ? 32'h04c11db7 : 32'h0000065b) : 32'd0);
  wire [19:0] header_info_next = {plain, info[19:1]};
  wire [7:0] byte_next = {plain, byte_shifts[bit_lane][7:1]};
  wire [4:0] bit_inc = bit_count + 1'b1;
  wire [10:0] byte_inc = byte_index + 1'b1;
  wire [5:0] sync_inc = sync_count + 1'b1;
  wire [11:0] header_init = sync_word[11:0];
  wire [31:0] body_init = crc32_mode ? crc_init : {8'd0, crc_init[23:0]};
  wire [8:0] sync_span = access16 ? 9'd496 : eight_sps ? 9'd248 : 9'd124;
  wire [63:0] hard_tag = native_sample - {55'd0, sync_span};
  wire searching = state == SEARCH;
  wire in_header = state == HEADER;
  wire in_header_crc = state == HEADER_CRC;
  wire in_payload = state == PAYLOAD;
  wire in_body_crc = state == BODY_CRC;
  wire can_shift_sync = sync_count < 32;
  wire hard_sync = searching && sync_match;
  wire header_last = state == HEADER_CRC && bit_count == 11;
  wire header_bad = crc_bad[bit_lane] || plain != crc12[11];
  wire empty_seal = header_last && !header_bad && connect_mode && info[2] && length == 0;
  wire invalid_header = header_last && !header_bad && connect_mode &&
                        (info[2] || length == 0) && !empty_seal;
  wire header_done = header_last && (header_bad || invalid_header || empty_seal);
  wire byte_end = state == PAYLOAD && bit_count == 7;
  wire body_last = state == BODY_CRC && bit_count == (crc32_mode ? 5'd31 : 5'd23);
  wire body_bad = crc_bad[bit_lane] || plain != body_msb;
  reg [2:0] state_next;
  always @* begin
    state_next = state;
    case (state)
      SEARCH: if (sync_match) state_next = HEADER;
      HEADER: if (bit_count == 19) state_next = HEADER_CRC;
      HEADER_CRC:
      if (header_last) state_next = header_done ? SEARCH : length == 0 ? BODY_CRC : PAYLOAD;
      PAYLOAD: if (byte_end && byte_index == length - 11'd1) state_next = BODY_CRC;
      BODY_CRC: if (body_last) state_next = SEARCH;
      default: state_next = SEARCH;
    endcase
  end
  wire reset_bit_count = hard_sync || (state == HEADER && bit_count == 19) || header_last ||
                         byte_end || body_last;
  wire reset_sync = hard_sync || header_done || body_last;
  wire active_accept = active_bit_valid && !clear && !gap;
  wire parsing = active_accept && !full[bit_lane];

  // One payload write per symbol edge. Each phase retains its own address
  // space, including while a processing-clock lease reads another phase.
  (* ram_style = "block" *) reg [7:0] mem[0:8191];
  always @(posedge clk) begin
    if (parsing && byte_end) mem[{bit_lane, byte_index}] <= byte_next;
  end
  reg [7:0] read_byte;
  generate
    if (PAYLOAD_READ_CLOCK) begin : processing_read_select
      always @(posedge rd_clk) if (payload_rd_en) read_byte <= mem[{payload_rd_phase, rd_addr}];
      assign rd_data = read_byte;
    end else begin : source_read_select
      // A clear selects phase zero even on idle cycles. Save its previous
      // read result when leaving that bank, just as a disabled RAM port holds it.
      reg last_read_zero;
      reg [7:0] saved_zero;
      always @(posedge clk) begin
        if (frame_valid) begin
          read_byte <= mem[{selected, rd_addr}];
          if (last_read_zero && selected != 0) saved_zero <= read_byte;
          last_read_zero <= selected == 0;
        end
      end
      assign rd_data = read_selected == 0 && !last_read_zero ? saved_zero : read_byte;
    end
  endgenerate


  localparam KEY_BITS = GROUP_AGGREGATE ? 48 : 128;
  wire [4*KEY_BITS-1:0] lane_keys;
  wire [127:0] sync32;
  wire [3:0] group_closed, discard, lane_consume;
  assign ev_terminal = SINGLE_TRACK ? source_now : native_sample;
  genvar g;
  generate
    for (g = 0; g < 4; g = g + 1) begin : lanes
      localparam [1:0] PHASE = g;
      assign lane_keys[g*KEY_BITS+:KEY_BITS] = GROUP_AGGREGATE ?
          {segments[g][15:0], samples[g][31:0]} : {segments[g], samples[g]};
      assign sync32[g*32+:32] = samples[g][31:0];
      // Empty A2 seals on its header edge. Wait two more symbols so a late
      // ARM can claim or reject an earlier phase before publication.
      // A segment boundary closes the old group as well. Nonempty bodies
      // already end later than this horizon and keep the two-clock return.
      // The extra bit is the borrow: retain the full unsigned ordering,
      // including rollback/wrap, without a second 64-bit comparison.
      wire [10:0] close_age = access16 ? 11'd1040 : eight_sps ? 11'd520 : 11'd260;
      wire [63:0] present_sample = SINGLE_TRACK ? source_now : native_sample;
      wire header_complete;
      if (GROUP_AGGREGATE) begin : modulo_age
        (* use_dsp = "yes" *) wire signed [31:0] age;
        assign age = present_sample[31:0] - samples[g][31:0];
        assign header_complete = age > $signed({21'b0, close_age});
      end else begin : absolute_age
        wire [64:0] age = {1'b0, present_sample} - {1'b0, samples[g]};
        assign header_complete = !age[64] && (|age[63:11] || age[10:0] > close_age);
      end
      assign group_closed[g] = !connect_mode || !infos[g][2] || segment != segments[g] ||
                header_complete;
      if (1) begin : lane
        reg [2:0] state;
        reg full;
        reg [31:0] sync_shift;
        reg [5:0] sync_count;
        reg [4:0] bit_count;
        reg [10:0] byte_index;
        reg [7:0] byte_shift;
        reg [6:0] white;
        reg [11:0] crc12;
        reg [31:0] body_crc;
        reg bad;
        reg [19:0] info;
        reg [63:0] sync_sample, sync_segment, last_sample;
        assign states[g] = state;
        assign sync_shifts[g] = sync_shift;
        assign sync_counts[g] = sync_count;
        assign bit_counts[g] = bit_count;
        assign byte_indices[g] = byte_index;
        assign byte_shifts[g] = byte_shift;
        assign whiteners[g] = white;
        assign crc12s[g] = crc12;
        assign body_crcs[g] = body_crc;
        assign crc_bad[g] = bad;
        assign infos[g] = info;
        assign samples[g] = sync_sample;
        assign segments[g] = sync_segment;
        assign lengths[g] = connect_mode ? info[19:9] : {3'd0, info[19:12]};

        wire bit_valid = active_bit_valid && bit_lane == PHASE;
        wire accept = bit_valid && !clear && !gap;
        wire parse = accept && !full;
        wire consume = lane_consume[g];
        wire soft_claim = SINGLE_TRACK && g < 2 && g == free_lane && !candidate_held && soft_sync;
        wire fenced = RX_RESERVATIONS && !admission && state == SEARCH;
        // Raw probe for hierarchical observers, including on idle phases.
        // All functional match decisions use the shared active-phase comparator.
        wire sync_hit = sync_count >= 31 && {s_bit, sync_shift[31:1]} == sync_word;
        wire crc12_fail = parse && header_last && header_bad;
        wire overflow = accept && full && sync_match;
        assign lane_drained[g] = state == SEARCH && !full && (admission || sync_count == 0) &&
                                 !(accept && sync_match) && !(soft_claim && admission);
        assign fail12[g] = crc12_fail;
        assign fail24[g] = parse && body_last && body_bad && !crc32_mode;
        assign fail32[g] = parse && body_last && body_bad && crc32_mode;
        assign unsupported[g] = parse && invalid_header;
        assign ev_header_ok[g] = parse && header_last && !header_bad && !invalid_header;
        assign ev_body_ok[g] = parse && ((body_last && !body_bad) || empty_seal);
        assign ev_body_fail[g] = parse && body_last && body_bad;
        assign ev_truncated[g] = gap && !clear && !full && (state == PAYLOAD || state == BODY_CRC);
        assign ev_last[g*64+:64] = ev_body_fail[g] ? native_sample : last_sample;
        assign ev_progress[g*32+:32] = {3'd0, bit_count, 5'd0, byte_index, 5'd0, state};
        assign tap_payload[g] = parse && state == PAYLOAD;
        assign tap_crc[g] = parse && state == BODY_CRC;
        // The observation bus exposes each lane's raw shift input even between strobes.
        assign tap_plain[g] = s_bit ^ white[6];
        assign tap_byte_valid[g] = parse && byte_end;
        assign tap_byte_data[g*8+:8] = {tap_plain[g], byte_shift[7:1]};
        assign tap_byte_index[g*11+:11] = byte_index;

        always @(posedge clk) begin
          if (clear) begin
            full <= 0;
            state <= SEARCH;
            sync_shift <= 0;
            sync_count <= 0;
            bit_count <= 0;
            byte_index <= 0;
            byte_shift <= 0;
            white <= 0;
            crc12 <= 0;
            body_crc <= 0;
            bad <= 0;
            info <= 0;
            sync_sample <= 0;
            sync_segment <= 0;
            last_sample <= 0;
          end else begin
            if (consume) full <= 0;
            if (parse) last_sample <= native_sample;
            if (gap) begin
              state <= SEARCH;
              sync_shift <= bit_valid ? {s_bit, 31'd0} : 0;
              sync_count <= bit_valid;
              bit_count <= 0;
              bad <= 0;
            end else if (soft_claim && !full && (!RX_RESERVATIONS || admission)) begin
              state <= HEADER;
              sync_shift <= 0;
              sync_count <= 0;
              sync_sample <= soft_sync_sample;
              sync_segment <= segment;
              last_sample <= soft_sync_sample + 64'd124;
              info <= 0;
              white <= seed;
              crc12 <= header_init;
              body_crc <= body_init;
              bit_count <= 0;
              byte_index <= 0;
              bad <= 0;
            end else if (full) begin
              if (consume) begin
                state <= SEARCH;
                sync_shift <= bit_valid ? {s_bit, 31'd0} : 0;
                sync_count <= bit_valid;
              end else if (bit_valid) begin
                sync_shift <= sync_next;
                if (can_shift_sync) sync_count <= sync_inc;
              end
            end else if (fenced) begin
              sync_shift <= 0;
              sync_count <= 0;
            end else if (bit_valid) begin
              state <= state_next;
              if (hard_sync) begin
                sync_sample <= hard_tag;
                sync_segment <= segment;
                info <= 0;
                white <= seed;
                crc12 <= header_init;
                body_crc <= body_init;
                byte_shift <= 0;
              end
              if (searching) sync_shift <= sync_next;
              if (header_done || body_last) sync_shift <= 0;
              if (reset_sync) sync_count <= 0;
              else if (searching && can_shift_sync) sync_count <= sync_inc;
              if (reset_bit_count) bit_count <= 0;
              else if (in_header || in_header_crc || in_payload || in_body_crc)
                bit_count <= bit_inc;
              if (in_header || in_header_crc || in_payload || in_body_crc) white <= white_next;
              if (in_header) info <= header_info_next;
              if (in_header) crc12 <= crc12_next;
              if (in_header_crc) crc12 <= crc12_shift;
              if (in_payload) begin
                body_crc   <= body_next;
                byte_shift <= byte_next;
              end
              if (in_body_crc) body_crc <= body_shift;
              if (hard_sync) byte_index <= 0;
              else if (byte_end) byte_index <= byte_inc;
              if (hard_sync || header_last || body_last) bad <= 0;
              else if (in_header_crc) bad <= header_bad;
              else if (in_body_crc) bad <= body_bad;
              if (empty_seal || (body_last && !body_bad)) full <= 1;
            end
          end
        end
      end
      assign full[g] = lane.full;
      assign overflow[g] = lane.overflow;
      assign ev_segment[g*64+:64] = segments[g];
      assign ev_info[g*20+:20] = infos[g];
      assign ev_sync[g*64+:64] = samples[g];
    end
  endgenerate

  wire [3:0] publish_pending;
  wire arbitration_drained;
  // Keep the reply executor's hierarchical probes at the receiver boundary.
  localparam GROUP_BITS = GROUP_AGGREGATE ? 16 : 192;
  wire [3:0] publish_allowed;
  wire [4*GROUP_BITS-1:0] publish_group;
  wire [GROUP_BITS-1:0] publish_retired_group;
  sle_phy_rx_publish_arbiter #(
      .REPLY_ADMISSION(REPLY_ADMISSION),
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .FRAME_LEASE(FRAME_LEASE),
      .GROUP_AGGREGATE(GROUP_AGGREGATE),
      .GROUP_BITS(GROUP_BITS),
      .KEY_BITS(KEY_BITS)
  ) publish (
      .clk(clk),
      .clear(clear),
      .full(full),
      .lane_keys(lane_keys),
      .group_closed(group_closed),
      .ev_body_ok(ev_body_ok),
      .reply_publish_valid(reply_publish_valid),
      .reply_publish_allow(reply_publish_allow),
      .transport_publish_valid(transport_publish_valid),
      .transport_publish_allow(transport_publish_allow),
      .payload_hold(payload_hold),
      .frame_ready(frame_ready),
      .frame_valid(frame_valid),
      .selected(selected),
      .selected_valid(selected_valid),
      .discard(discard),
      .consume(lane_consume),
      .publish_pending(publish_pending),
      .publish_allowed(publish_allowed),
      .publish_group(publish_group),
      .publish_retired_group(publish_retired_group),
      .arbitration_drained(arbitration_drained)
  );

  sle_phy_rx_group_aggregate #(
      .GROUP_AGGREGATE(GROUP_AGGREGATE)
  ) aggregate (
      .clk(clk),
      .clear(clear),
      .access16(access16),
      .ev_header_ok(ev_header_ok),
      .ev_body_ok(ev_body_ok),
      .ev_body_fail(ev_body_fail),
      .ev_truncated(ev_truncated),
      .sync32(sync32),
      .ev_info(ev_info),
      .terminal_low(ev_terminal[23:0]),
      .agg_hdr_valid(agg_hdr_valid),
      .agg_hdr_lanes(agg_hdr_lanes),
      .agg_hdr_agree_lanes(agg_hdr_agree_lanes),
      .agg_hdr_within24_lanes(agg_hdr_within24_lanes),
      .agg_hdr_sync32(agg_hdr_sync32),
      .agg_hdr_info(agg_hdr_info),
      .agg_body_valid(agg_body_valid),
      .agg_body_ok_lanes(agg_body_ok_lanes),
      .agg_body_fail_lanes(agg_body_fail_lanes),
      .agg_body_trunc_lanes(agg_body_trunc_lanes),
      .agg_body_sync32(agg_body_sync32),
      .agg_body_info(agg_body_info),
      .agg_body_sync_low(agg_body_sync_low),
      .agg_terminal_low(agg_terminal_low)
  );

  // Sealed parser lanes and pending publication/arbitration are producer
  // work. Retained queue frames live downstream and are deliberately absent.
  assign groups_drained = (&lane_drained) && !selected_valid && arbitration_drained &&
        (!REPLY_ADMISSION || !(|publish_pending)) && !(|ev_header_ok) && !(|ev_body_ok) &&
        !(|ev_body_fail) && !(|ev_truncated) && !agg_hdr_valid && !agg_body_valid;

  always @(posedge clk) begin
    if (rst) begin
      crc12_fail_count <= 0;
      crc24_fail_count <= 0;
      crc32_fail_count <= 0;
      unsupported_count <= 0;
      overflow_count <= 0;
      gap_count <= 0;
    end else begin
      // At most one lane accepts a bit per clock, hence OR is a sum.
      if ((|fail12) && crc12_fail_count != 32'hffffffff)
        crc12_fail_count <= crc12_fail_count + 1'b1;
      if ((|fail24) && crc24_fail_count != 32'hffffffff)
        crc24_fail_count <= crc24_fail_count + 1'b1;
      if ((|fail32) && crc32_fail_count != 32'hffffffff)
        crc32_fail_count <= crc32_fail_count + 1'b1;
      if ((|unsupported) && unsupported_count != 32'hffffffff)
        unsupported_count <= unsupported_count + 1'b1;
      if ((|overflow) && overflow_count != 32'hffffffff) overflow_count <= overflow_count + 1'b1;
      if (gap && gap_count != 32'hffffffff) gap_count <= gap_count + 1'b1;
    end
    if (control) begin
      have_sample <= 0;
      expected_sample <= 1;
      sample_wrap <= 0;
      segment <= 0;
    end else begin
      if (take) begin
        expected_sample <= s_sample + 64'd1;
        sample_wrap <= &s_sample;
        have_sample <= 1;
      end
      if (gap) segment <= segment + 64'd1;
    end
    if (clear) read_selected <= 0;
    else if (frame_valid) read_selected <= selected;
  end
endmodule
