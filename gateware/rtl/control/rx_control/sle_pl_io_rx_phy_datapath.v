// SPDX-License-Identifier: AGPL-3.0-only
// The l_clk parsers own their payload banks through consume. Only descriptors
// are registered for multi-context offers. Passive reads bypass the queue.
module sle_pl_io_rx_phy_datapath #(
    parameter integer MULTIRATE = 0,
    parameter integer FT2_ACTIVE = 0,
    parameter integer TX_LMAC = 0,
    parameter integer REPLY_ADMISSION = 0,
    parameter integer RX_RESERVATIONS = 0,
    parameter integer GROUP_AGGREGATE = 0,
    parameter integer CONTEXT_COUNT = 1,
    parameter integer RETAINED_DIAGNOSTICS = 0
) (
    input wire l_clk,
    input wire source_resetn,
    input wire sample_valid,
    input wire phy_enabled_src,
    input wire phy_cancel_src,
    input wire phy_configure_src,
    input wire phy_cfg_src,
    input wire phy_connect_src,
    input wire phy_crc32_src,
    input wire phy_cfg_rejected_src,
    input wire ft2_rx_no_pilot_src,
    input wire [1:0] phy_rate_src,
    input wire [1:0] rx_link_rate_src,
    input wire rx_ft2_link_src,
    input wire rx_ft2_pilot4_src,
    input wire fast_rx_src,
    input wire source_rx_admission,
    input wire [6:0] phy_seed_src,
    input wire [6:0] rx_lmac_event_seed_src,
    input wire [23:0] phy_lid_src,
    input wire [31:0] phy_init_src,
    input wire [15:0] data_i,
    input wire [15:0] data_q,
    input wire [63:0] source_now_src,
    output wire phy_ready_src,
    output wire phy_cfg_busy_src,
    output wire phy_cfg_reject_src,
    output wire phy_live_src,
    output wire parser_groups_drained_src,
    output reg phy_backpressure_fault_src,
    output wire [31:0] phy_crc12_src,
    output wire [31:0] phy_crc24_src,
    output wire [31:0] phy_crc32_fail_src,
    output wire [31:0] phy_unsupported_src,
    output wire [31:0] phy_duplicates_src,
    output wire [31:0] phy_gap_src,
    output wire [31:0] phy_overflow_src,
    // Publication verdicts and parser timing
    input wire [3:0] rx_publish_valid_src,
    input wire [3:0] rx_transport_publish_valid_src,
    input wire [199:0] rx_publish_allow_src,
    input wire [23:0] rx_transport_publish_allow_src,
    output wire ft2_frame_done,
    output wire ft2_body_fail,
    output wire ft2_truncated,
    output wire [63:0] ft2_anchor,
    output wire [63:0] ft2_terminal,
    output wire [19:0] ft2_info,
    output wire [31:0] rx_ft2_last32_src,
    output wire [3:0] ev_header_ok_raw,
    output wire [3:0] ev_body_ok_raw,
    output wire [3:0] ev_body_fail_raw,
    output wire [3:0] ev_truncated_raw,
    output wire [255:0] ev_last_raw,
    output wire [255:0] rx_ev_sync_src,
    output wire [255:0] rx_ev_segment_src,
    output wire [79:0] rx_ev_info_src,
    output wire [23:0] rx_ev_terminal_low_src,
    output wire [3:0] rx_ev_header_ok_src,
    output wire [3:0] rx_ev_body_ok_src,
    output wire [3:0] rx_ev_body_fail_src,
    output wire [3:0] rx_ev_truncated_src,
    output wire [3:0] rx_tap_byte_valid_src,
    output wire [31:0] rx_tap_byte_data_src,
    output wire [43:0] rx_tap_byte_index_src,
    output wire rx_agg_hdr_valid_src,
    output wire rx_agg_body_valid_src,
    output wire [3:0] rx_agg_hdr_lanes_src,
    output wire [3:0] rx_agg_hdr_agree_lanes_src,
    output wire [3:0] rx_agg_hdr_within24_lanes_src,
    output wire [3:0] rx_agg_body_ok_lanes_src,
    output wire [3:0] rx_agg_body_fail_lanes_src,
    output wire [3:0] rx_agg_body_trunc_lanes_src,
    output wire [31:0] rx_agg_hdr_sync32_src,
    output wire [31:0] rx_agg_body_sync32_src,
    output wire [19:0] rx_agg_hdr_info_src,
    output wire [19:0] rx_agg_body_info_src,
    output wire [23:0] rx_agg_body_sync_low_src,
    output wire [23:0] rx_agg_terminal_low_src,
    output wire [127:0] rx_diag_progress_src,
    output wire [63:0] rx_diag_frame_src,
    output wire [10:0] rx_diag_length_src,
    // Parser bank and queue offer
    output wire phy_input_valid_src,
    output wire phy_input_consume_src,
    output wire [63:0] phy_input_sample_src,
    output wire [23:0] phy_input_last_low,
    input wire queue_consume,
    input wire [10:0] queue_rd_addr,
    output wire [7:0] phy_input_rd_data_src,
    output wire queue_offer,
    output wire offer_idle,
    output wire queue_connect,
    output wire queue_crc32,
    output wire [10:0] queue_length,
    output wire [19:0] queue_info,
    output wire [63:0] queue_sample,
    output wire [63:0] queue_segment,
    output wire [23:0] queue_last_low,
    // Frozen snapshot read port
    input wire retained_valid,
    input wire retained_connect,
    input wire retained_crc32,
    input wire copy_pop,
    input wire [10:0] retained_length,
    input wire [10:0] phy_copy_addr_src,
    input wire [19:0] retained_info,
    input wire [63:0] retained_sample,
    input wire [63:0] retained_segment,
    input wire [1:0] retained_phase,
    input wire [7:0] retained_data,
    output wire phy_frame_valid_src,
    output wire phy_frame_connect_src,
    output wire phy_frame_crc32_src,
    output wire [10:0] phy_frame_length_src,
    output wire [19:0] phy_frame_info_src,
    output wire [63:0] phy_frame_sample_src,
    output wire [63:0] phy_frame_segment_src,
    output wire [1:0] phy_frame_phase_src,
    output wire [7:0] phy_read_data_src
);
  wire ft2_valid;
  wire [7:0] ft2_data;
  wire [35:0] ft2_header;
  wire [63:0] ft2_sync, ft2_last;
  wire ft2_busy, ft2_header_valid, ft2_crc_ok, ft2_aborted, ft2_sync_ready;
  assign rx_ft2_last32_src = ft2_terminal[31:0];
  reg ft2_header_live;
  always @(posedge l_clk) begin
    if (!source_resetn || phy_cancel_src || phy_configure_src || ft2_frame_done || ft2_aborted)
      ft2_header_live <= 0;
    else if (ft2_header_valid) ft2_header_live <= 1;
  end
  assign ft2_truncated = ft2_aborted && ft2_header_live;
  wire ft2_body_pass = ft2_frame_done && (ft2_info[2] || ft2_crc_ok);
  assign ft2_body_fail = ft2_frame_done && !ft2_info[2] && !ft2_crc_ok;
  reg  ft2_public;
  // The reply executor qualifies the sealed bank before the queue can lease it.
  wire ft2_denied = rx_transport_publish_valid_src[0] && !rx_transport_publish_allow_src[0];
  wire ft2_pop = rx_ft2_link_src && ((ft2_public && queue_consume) || ft2_denied);
  always @(posedge l_clk) begin
    if (!source_resetn || !rx_ft2_link_src || phy_cancel_src || phy_configure_src || ft2_pop)
      ft2_public <= 0;
    else if (ft2_valid && rx_transport_publish_valid_src[0])
      ft2_public <= rx_transport_publish_allow_src[0];
  end
  if (FT2_ACTIVE) begin : connected_ft2_receiver
    wire [63:0] word;
    reg  [ 5:0] event_slot;
    always @(posedge l_clk)
      if (phy_configure_src)
        event_slot <= phy_cfg_src ? phy_seed_src[5:0] : rx_lmac_event_seed_src[5:0];
    sle_phy_ft2_sync sync (
        .clk  (l_clk),
        .rst  (!source_resetn),
        .load (phy_cfg_src && rx_ft2_link_src),
        .lid  (phy_lid_src),
        .valid(ft2_sync_ready),
        .word (word)
    );
    sle_phy_ft2_rx_shared rx (
        .clk(l_clk),
        .rst(!source_resetn || !rx_ft2_link_src || phy_cancel_src || phy_cfg_src),
        .enable(rx_ft2_link_src && ft2_sync_ready && !ft2_valid &&
                (source_rx_admission || ft2_busy)),
        .cancel(phy_cancel_src || phy_configure_src),
        .s_valid(sample_valid),
        .s_i(data_i),
        .s_q(data_q),
        .s_sample(source_now_src),
        .a2_mode(rx_ft2_link_src),
        .rate(rx_link_rate_src),
        .pilot4(rx_ft2_pilot4_src),
        .no_data_pilot(rx_ft2_link_src && ft2_rx_no_pilot_src),
        .cfg_sync_word(word),
        .cfg_slot(event_slot),
        .cfg_crc_init(phy_init_src[23:0]),
        .rd_addr(queue_rd_addr[7:0]),
        .frame_pop(ft2_pop),
        .rd_data(ft2_data),
        .frame_valid(ft2_valid),
        .frame_header(ft2_header),
        .frame_sync_sample(ft2_sync),
        .frame_last_sample(ft2_last),
        .candidate_busy(ft2_busy),
        .candidate_abort(ft2_aborted),
        .header_valid(ft2_header_valid),
        .header_info(ft2_info),
        .frame_done(ft2_frame_done),
        .crc24_ok(ft2_crc_ok),
        .a2_sync_sample(ft2_anchor),
        .a2_last_sample(ft2_terminal)
    );
  end else begin : no_ft2_receiver
    assign {ft2_busy, ft2_header_valid, ft2_frame_done, ft2_crc_ok, ft2_aborted,
            ft2_sync_ready, ft2_info, ft2_anchor, ft2_terminal} = 0;
    assign {ft2_valid, ft2_data, ft2_header, ft2_sync, ft2_last} = 0;
  end

  // The FT1 filter compensates its one-sample delay in the digital tags.
  wire phy_input_connect_src, phy_input_crc32_src;
  wire [10:0] phy_input_length_src, phy_input_rd_addr_src;
  wire [ 19:0] phy_input_info_src;
  wire [ 63:0] phy_input_segment_src;
  wire [  1:0] phy_input_phase_src;
  wire [255:0] ev_segment_raw;
  wire [127:0] ev_progress_raw;
  assign rx_diag_progress_src = RETAINED_DIAGNOSTICS ? ev_progress_raw : 128'd0;
  assign rx_diag_frame_src = RETAINED_DIAGNOSTICS ? phy_input_sample_src : 64'd0;
  assign rx_diag_length_src = RETAINED_DIAGNOSTICS ? phy_input_length_src : 11'd0;
  wire [63:0] ev_terminal_raw;
  assign rx_ev_terminal_low_src = ev_terminal_raw[23:0];
  wire [3:0] tap_payload_raw, tap_crc_raw, tap_plain_raw;
  wire [3:0] tap_byte_valid_raw;
  wire agg_hdr_valid_raw, agg_body_valid_raw;
  wire [3:0] agg_hdr_lanes_raw, agg_hdr_agree_lanes_raw, agg_hdr_within24_lanes_raw;
  wire [31:0] agg_hdr_sync32_raw, agg_body_sync32_raw;
  wire [19:0] agg_hdr_info_raw, agg_body_info_raw;
  wire [3:0] agg_body_ok_lanes_raw, agg_body_fail_lanes_raw, agg_body_trunc_lanes_raw;
  wire [23:0] agg_body_sync_low_raw, agg_terminal_low_raw;
  assign phy_input_last_low = rx_ft2_link_src ? ft2_last[23:0] : ev_last_raw[phy_input_phase_src*64+:24];
  wire g_valid, g_connect, g_crc32, g_drained, g_ready;
  wire [10:0] g_length;
  wire [19:0] g_info;
  wire [63:0] g_anchor, g_segment;
  wire [1:0] g_phase;
  wire [7:0] g_data;
  assign {phy_input_valid_src, phy_input_connect_src, phy_input_crc32_src, phy_input_length_src,
              phy_input_info_src, phy_input_sample_src, phy_input_segment_src, phy_input_phase_src,
              phy_input_rd_data_src} = rx_ft2_link_src ?
          {ft2_valid && ft2_public, 1'b1, 1'b0, ft2_header[27:17], ft2_header[27:8], ft2_sync, 64'd0, 2'd0, ft2_data} :
          {g_valid, g_connect, g_crc32, g_length, g_info, g_anchor, g_segment, g_phase, g_data};
  assign parser_groups_drained_src = rx_ft2_link_src ? !ft2_busy && !ft2_valid : g_drained;
  assign phy_ready_src = rx_ft2_link_src ? ft2_sync_ready : g_ready;
  sle_phy_rx_frame_chain #(
      .IQ_SMOOTH(1),
      .MULTIRATE(MULTIRATE),
      .REPLY_ADMISSION(REPLY_ADMISSION),
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .GROUP_AGGREGATE(GROUP_AGGREGATE)
  ) i_phy_rx (
      .clk(l_clk),
      .admission(source_rx_admission || fast_rx_src),
      .groups_drained(g_drained),
      .rst(!source_resetn),
      .cancel(phy_cancel_src || rx_ft2_link_src),
      // Every reserved EVENT reloads the drained PHY parser's seed, also
      // in unconnected RX_ONLY/A1 mode. Owner/epoch identities stay intact.
      .cfg_load(phy_configure_src && !rx_ft2_link_src),
      .cfg_rate(phy_rate_src),
      .cfg_factory(1'b0),
      .cfg_seed(TX_LMAC && !phy_cfg_src ? rx_lmac_event_seed_src : phy_seed_src),
      .cfg_connect(phy_connect_src),
      .cfg_lid(phy_lid_src),
      .cfg_crc32(phy_crc32_src),
      .cfg_crc_init(phy_init_src),
      .cfg_busy(phy_cfg_busy_src),
      .cfg_valid(),
      .cfg_reject(phy_cfg_reject_src),
      .cfg_error(),
      .cfg_reject_count(),
      .s_valid(sample_valid && phy_enabled_src && !rx_ft2_link_src),
      .s_ready(g_ready),
      .s_i(data_i),
      .s_q(data_q),
      .s_sample(source_now_src),
      .frame_valid(g_valid),
      .frame_ready(phy_input_consume_src),
      .frame_connect(g_connect),
      .frame_crc32(g_crc32),
      .frame_length(g_length),
      .frame_info(g_info),
      .frame_sample(g_anchor),
      .frame_segment(g_segment),
      .frame_phase(g_phase),
      .rd_addr(phy_input_rd_addr_src),
      .rd_data(g_data),
      .duplicates(phy_duplicates_src),
      .crc12_fail_count(phy_crc12_src),
      .crc24_fail_count(phy_crc24_src),
      .crc32_fail_count(phy_crc32_fail_src),
      .unsupported_count(phy_unsupported_src),
      .overflow_count(phy_overflow_src),
      .gap_count(phy_gap_src),
      .ev_header_ok(ev_header_ok_raw),
      .ev_body_ok(ev_body_ok_raw),
      .ev_body_fail(ev_body_fail_raw),
      .ev_truncated(ev_truncated_raw),
      .ev_info(rx_ev_info_src),
      .ev_sync(rx_ev_sync_src),
      .reply_publish_valid(rx_publish_valid_src),
      .reply_publish_allow(rx_publish_allow_src),
      .transport_publish_valid(rx_transport_publish_valid_src),
      .transport_publish_allow(rx_transport_publish_allow_src),
      .agg_hdr_valid(agg_hdr_valid_raw),
      .agg_hdr_lanes(agg_hdr_lanes_raw),
      .agg_hdr_agree_lanes(agg_hdr_agree_lanes_raw),
      .agg_hdr_within24_lanes(agg_hdr_within24_lanes_raw),
      .agg_hdr_sync32(agg_hdr_sync32_raw),
      .agg_hdr_info(agg_hdr_info_raw),
      .agg_body_valid(agg_body_valid_raw),
      .agg_body_ok_lanes(agg_body_ok_lanes_raw),
      .agg_body_fail_lanes(agg_body_fail_lanes_raw),
      .agg_body_trunc_lanes(agg_body_trunc_lanes_raw),
      .agg_body_sync32(agg_body_sync32_raw),
      .agg_body_info(agg_body_info_raw),
      .agg_body_sync_low(agg_body_sync_low_raw),
      .agg_terminal_low(agg_terminal_low_raw),
      .ev_segment(ev_segment_raw),
      .ev_last(ev_last_raw),
      .ev_progress(ev_progress_raw),
      .ev_terminal(ev_terminal_raw),
      .tap_payload(tap_payload_raw),
      .tap_crc(tap_crc_raw),
      .tap_plain(tap_plain_raw),
      .tap_byte_valid(tap_byte_valid_raw),
      .tap_byte_data(rx_tap_byte_data_src),
      .tap_byte_index(rx_tap_byte_index_src)
  );

  // In the exclusive receive-only mode PHY_READ copies directly from the
  // CRC-accepted parser bank. Both metadata and bytes remain pinned to POP.
  assign phy_input_consume_src = fast_rx_src ? copy_pop : queue_consume;
  assign phy_input_rd_addr_src = fast_rx_src ? phy_copy_addr_src : queue_rd_addr;
  assign {phy_frame_valid_src, phy_frame_connect_src, phy_frame_crc32_src,
          phy_frame_length_src, phy_frame_info_src, phy_frame_sample_src,
          phy_frame_segment_src, phy_frame_phase_src, phy_read_data_src} =
      fast_rx_src ? {phy_input_valid_src, phy_input_connect_src, phy_input_crc32_src,
          phy_input_length_src, phy_input_info_src, phy_input_sample_src,
          phy_input_segment_src, phy_input_sample_src[1:0], phy_input_rd_data_src} :
          {retained_valid, retained_connect, retained_crc32, retained_length,
           retained_info, retained_sample, retained_segment, retained_phase, retained_data};

  // The parser pins its bank and metadata until the queue consumes the
  // frame. Register the offer for the multi-slot local queue so parser
  // arbitration cannot drive all of the saved owners' write enables.
  wire [184:0] parser_metadata = {
    phy_input_connect_src,
    phy_input_crc32_src,
    phy_input_length_src,
    phy_input_info_src,
    phy_input_sample_src,
    phy_input_segment_src,
    phy_input_last_low
  };
  if (CONTEXT_COUNT > 1) begin : held_frame_offer
    reg offered;
    reg [184:0] metadata;
    always @(posedge l_clk) begin
      if (!source_resetn || phy_cancel_src || phy_configure_src || phy_input_consume_src)
        offered <= 0;
      else if (phy_input_valid_src) offered <= 1;
      if (!offered) metadata <= parser_metadata;
    end
    assign queue_offer = offered;
    assign offer_idle = !offered && !phy_input_valid_src;
    assign {queue_connect,queue_crc32,queue_length,queue_info,queue_sample,
            queue_segment,queue_last_low} = metadata;
  end else begin : direct_frame_offer
    assign queue_offer = phy_input_valid_src;
    assign offer_idle = 1'b1;
    assign {queue_connect,queue_crc32,queue_length,queue_info,queue_sample,
            queue_segment,queue_last_low} = parser_metadata;
  end

  // Suppress stale verdicts on the cancel edge. FT2 uses aggregate lane 0.
  assign phy_live_src = phy_enabled_src && !phy_cancel_src && !phy_cfg_busy_src &&
        !phy_cfg_rejected_src;
  assign rx_ev_header_ok_src = phy_live_src ? ev_header_ok_raw : 4'd0;
  assign rx_ev_body_ok_src = phy_live_src ? ev_body_ok_raw : 4'd0;
  assign rx_ev_body_fail_src = phy_live_src ? ev_body_fail_raw : 4'd0;
  assign rx_ev_truncated_src = phy_live_src ? ev_truncated_raw : 4'd0;
  assign rx_tap_byte_valid_src = phy_live_src ? tap_byte_valid_raw : 4'd0;
  assign rx_agg_hdr_valid_src = phy_live_src && (rx_ft2_link_src ? ft2_header_valid : agg_hdr_valid_raw);
  assign rx_agg_hdr_lanes_src = rx_ft2_link_src ? 4'd1 : agg_hdr_lanes_raw;
  assign rx_agg_hdr_agree_lanes_src = rx_ft2_link_src ? 4'd1 : agg_hdr_agree_lanes_raw;
  assign rx_agg_hdr_within24_lanes_src = rx_ft2_link_src ? 4'd1 : agg_hdr_within24_lanes_raw;
  assign rx_agg_hdr_sync32_src = rx_ft2_link_src ? ft2_anchor[31:0] : agg_hdr_sync32_raw;
  assign rx_agg_hdr_info_src = rx_ft2_link_src ? ft2_info : agg_hdr_info_raw;
  assign rx_agg_body_valid_src = phy_live_src && (rx_ft2_link_src ? (ft2_frame_done || ft2_truncated) : agg_body_valid_raw);
  assign rx_agg_body_ok_lanes_src = rx_ft2_link_src ? {3'd0, ft2_body_pass} : agg_body_ok_lanes_raw;
  assign rx_agg_body_fail_lanes_src = rx_ft2_link_src ? {3'd0, ft2_body_fail} : agg_body_fail_lanes_raw;
  assign rx_agg_body_trunc_lanes_src = rx_ft2_link_src ? {3'd0, ft2_truncated} : agg_body_trunc_lanes_raw;
  assign rx_agg_body_sync32_src = rx_ft2_link_src ? ft2_anchor[31:0] : agg_body_sync32_raw;
  assign rx_agg_body_info_src = rx_ft2_link_src ? ft2_info : agg_body_info_raw;
  assign rx_agg_body_sync_low_src = rx_ft2_link_src ? {18'd0, ft2_anchor[5:0]} : agg_body_sync_low_raw;
  assign rx_agg_terminal_low_src = rx_ft2_link_src ? {18'd0, ft2_terminal[5:0]} : agg_terminal_low_raw;
  assign rx_ev_segment_src = ev_segment_raw;

  // ADC is not backpressurable. Losing an admitted pair must never become
  // silently renumbered continuous data. Normal configured RX always accepts.
  always @(posedge l_clk) begin
    if (!source_resetn) phy_backpressure_fault_src <= 0;
    // Link setup (sync BCH/validation) is a bounded startup window; pairs
    // dropped there become a marked gap.
    else if (sample_valid && phy_enabled_src && !rx_ft2_link_src && !phy_configure_src && !phy_cfg_busy_src &&
                 !phy_ready_src)
      phy_backpressure_fault_src <= 1;
  end
endmodule
