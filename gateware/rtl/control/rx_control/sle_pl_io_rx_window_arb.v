// SPDX-License-Identifier: AGPL-3.0-only
// l_clk reservation, retirement and receive-only window verdicts. Queue
// credit and observation ports are local. DESTROY follows the drain fence.
module sle_pl_io_rx_window_arb #(
    parameter integer RX_RESERVATIONS = 0,
    parameter integer RX_RETAIN_SLOTS = 0,
    parameter integer SECURITY = 0,
    parameter integer RX_LMAC = 0,
    parameter integer TX_LMAC = 0,
    parameter integer OBJECT_ID_WIDTH = 64
) (
    input wire l_clk,
    input wire source_resetn,
    input wire source_anchor_load,
    input wire rx_reserve_request_src,
    input wire queue_reserve_ready,
    input wire rx_reservation_enable_src,
    input wire [3:0] rx_reserve_token_src,
    input wire [3:0] rx_credit_token_src,
    input wire [1:0] rx_observation_retire_src,
    input wire [1:0] rx_credit_mask_src,
    input wire [1:0] rx_reservation_ok_src,
    output wire queue_reserve_request,
    output wire rx_reserve_ready_src,
    output wire rx_retire_ready_src,
    output wire rx_retire_done_src,
    output wire [1:0] rx_retire_code_src,
    output wire [1:0] queue_retire,
    // The coherent reply context is valid on the commit edge.
    input wire [63:0] rx_epoch_src,
    input wire [63:0] rx_lmac_event_end_src,
    input wire [3:0] rx_observation_token_src,
    input wire [127:0] rx_observation0_src,
    input wire rx_reply_bank_queue,
    input wire rx_lmac_reply_nesn_src,
    input wire rx_lmac_reply_commit_src,
    input wire [1:0] rx_reply_prepared_queue,
    output wire [63:0] rx_event_epoch_queue,
    output wire [63:0] rx_event_end_queue,
    output wire [151:0] rx_reply_context_src,
    output wire rx_reply_bank_src,
    output wire rx_reply_nesn_src,
    output wire rx_reply_commit_src,
    output wire [1:0] rx_reply_prepared_src,
    input wire [OBJECT_ID_WIDTH-1:0] queue_current_id,
    input wire [OBJECT_ID_WIDTH-1:0] queue_lookahead_id,
    input wire [OBJECT_ID_WIDTH-1:0] queue_reply_id,
    input wire [OBJECT_ID_WIDTH-1:0] queue_acked_id,
    output wire [63:0] rx_lmac_current_id_src,
    output wire [63:0] rx_lmac_lookahead_id_src,
    output wire [63:0] rx_lmac_reply_id_src,
    output wire [63:0] rx_lmac_acked_id_src,
    // Reply executor verdicts and provisional parser failures
    input wire rx_failure_valid_src,
    input wire rx_failure_crc_src,
    input wire [63:0] rx_failure_anchor_src,
    input wire [23:0] rx_failure_terminal_low_src,
    input wire [19:0] rx_failure_info_src,
    input wire [31:0] rx_observation_window_open_src,
    input wire [31:0] rx_observation_window_close_src,
    input wire [3:0] ev_body_fail_raw,
    input wire [3:0] ev_truncated_raw,
    input wire [255:0] rx_ev_sync_src,
    input wire [255:0] ev_last_raw,
    input wire [79:0] rx_ev_info_src,
    input wire rx_ft2_link_src,
    input wire ft2_body_fail,
    input wire ft2_truncated,
    input wire [63:0] ft2_anchor,
    input wire [63:0] ft2_terminal,
    input wire [19:0] ft2_info,
    output wire queue_failure_valid,
    output wire queue_failure_crc,
    output wire [63:0] queue_failure_anchor,
    output wire [23:0] queue_failure_terminal,
    output wire [19:0] queue_failure_info,
    // Queue, host and snapshot fences
    input wire rx_freeze_src,
    input wire rx_lmac_take_src,
    input wire rx_reply_groups_drained_src,
    input wire source_bidir,
    input wire source_destroy,
    input wire snapshot_busy,
    input wire snapshot_scrub,
    input wire snapshot_destroyed,
    input wire phy_cfg_src,
    input wire phy_cfg_busy_src,
    input wire phy_cancel_src,
    input wire offer_idle,
    input wire parser_groups_drained_src,
    input wire queue_local_drained,
    input wire queue_lmac_quiet,
    input wire queue_host_drained_src,
    input wire queue_host_transport_idle,
    output wire rx_processing_quiet_queue,
    output wire rx_processing_drained_src,
    output wire rx_lmac_quiet_src,
    output wire rx_context_drained_source,
    output wire rx_context_erased_source,
    output wire groups_drained_next
);
  assign rx_event_epoch_queue = rx_epoch_src;
  assign rx_event_end_queue = rx_lmac_event_end_src;
  assign rx_reply_commit_src = rx_lmac_reply_commit_src;
  assign rx_reply_context_src = {
    rx_epoch_src, rx_observation_token_src, rx_observation0_src[63:0], rx_observation0_src[107:88]
  };
  assign rx_reply_bank_src = rx_reply_bank_queue;
  assign rx_reply_nesn_src = rx_lmac_reply_nesn_src;
  assign rx_reply_prepared_src = rx_reply_prepared_queue;

  generate
    if (OBJECT_ID_WIDTH < 64) begin : transport_id_pad
      assign rx_lmac_current_id_src = {{(64 - OBJECT_ID_WIDTH) {1'b0}}, queue_current_id};
      assign rx_lmac_lookahead_id_src = {{(64 - OBJECT_ID_WIDTH) {1'b0}}, queue_lookahead_id};
      assign rx_lmac_reply_id_src = {{(64 - OBJECT_ID_WIDTH) {1'b0}}, queue_reply_id};
      assign rx_lmac_acked_id_src = {{(64 - OBJECT_ID_WIDTH) {1'b0}}, queue_acked_id};
    end else begin : full_id_wire
      assign rx_lmac_current_id_src = queue_current_id;
      assign rx_lmac_lookahead_id_src = queue_lookahead_id;
      assign rx_lmac_reply_id_src = queue_reply_id;
      assign rx_lmac_acked_id_src = queue_acked_id;
    end
  endgenerate

  wire queue_groups_drained_src = queue_local_drained && offer_idle;
  wire event_bridge_idle;
  assign rx_reserve_ready_src  = queue_reserve_ready && event_bridge_idle;
  assign queue_reserve_request = rx_reserve_request_src && event_bridge_idle;
  generate
    if (SECURITY && RX_RESERVATIONS && RX_RETAIN_SLOTS) begin : retirement
      // The source arbiter issues a one-cycle mask and waits for a verdict.
      // Only a successful anchor changes epoch, and it strictly increases.
      // Preserve grants across STOP/FLUSH. A grant on the anchor edge still
      // observes the old epoch, so invalidation wins over reservation.
      reg grant_valid, done, rejected;
      reg [1:0] pending;
      wire matches_grant = grant_valid && rx_reserve_token_src == rx_credit_token_src;
      assign queue_retire = !rejected && queue_groups_drained_src ? pending : 2'b00;
      assign rx_retire_ready_src = !(|pending);
      assign rx_retire_done_src = done;
      assign rx_retire_code_src = {1'b0, rejected};
      assign event_bridge_idle = !(|pending) && !(|rx_observation_retire_src);
      always @(posedge l_clk) begin
        if (!source_resetn) begin
          grant_valid <= 0;
          pending <= 0;
          done <= 0;
          rejected <= 0;
        end else begin
          if (source_anchor_load) grant_valid <= 0;
          else if (queue_reserve_request && queue_reserve_ready) grant_valid <= 1;
          done <= 0;
          if (|pending) begin
            if (rejected || queue_groups_drained_src) begin
              pending <= 0;
              done <= 1;
            end
          end else if (|rx_observation_retire_src) begin
            pending  <= rx_observation_retire_src;
            rejected <= !matches_grant;
          end
        end
      end
    end else begin
      assign queue_retire = rx_observation_retire_src;
      assign {rx_retire_ready_src, event_bridge_idle} = 2'b11;
      assign {rx_retire_done_src, rx_retire_code_src} = 0;
    end
  endgenerate

  // Latch the first receive-only failure. A good phase may still win while
  // the parser, publication or copy is active. A reply verdict takes priority.
  reg window_failure_pending, window_failure_valid, window_failure_crc;
  reg [63:0] window_failure_anchor;
  reg [23:0] window_failure_terminal;
  reg [19:0] window_failure_info;
  assign queue_failure_valid = rx_failure_valid_src || window_failure_valid;
  assign queue_failure_crc = rx_failure_valid_src ? rx_failure_crc_src : window_failure_crc;
  assign queue_failure_anchor = rx_failure_valid_src ? rx_failure_anchor_src : window_failure_anchor;
  assign queue_failure_terminal = rx_failure_valid_src ? rx_failure_terminal_low_src : window_failure_terminal;
  assign queue_failure_info = rx_failure_valid_src ? rx_failure_info_src : window_failure_info;

  wire [3:0] window_crc_lanes = rx_ft2_link_src ? {3'd0, ft2_body_fail} : ev_body_fail_raw;
  wire [3:0] window_trunc_lanes = rx_ft2_link_src ? {3'd0, ft2_truncated} : ev_truncated_raw;
  wire [3:0] failed_window_lane;
  genvar failed_lane;
  generate
    for (failed_lane = 0; failed_lane < 4; failed_lane = failed_lane + 1) begin : failed_window
      wire [31:0] anchor = rx_ft2_link_src ? ft2_anchor[31:0] : rx_ev_sync_src[failed_lane*64+:32];
      wire lower = anchor >= rx_observation_window_open_src;
      wire upper = anchor < rx_observation_window_close_src;
      assign failed_window_lane[failed_lane] =
                (window_crc_lanes[failed_lane] || window_trunc_lanes[failed_lane]) &&
                (rx_observation_window_open_src > rx_observation_window_close_src ?
                 lower || upper : lower && upper);
    end
  endgenerate
  wire [1:0] first_failed_lane = failed_window_lane[0] ? 2'd0 :
        failed_window_lane[1] ? 2'd1 : failed_window_lane[2] ? 2'd2 : 2'd3;
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      window_failure_pending <= 0;
      window_failure_valid <= 0;
      window_failure_crc <= 0;
      window_failure_anchor <= 0;
      window_failure_terminal <= 0;
      window_failure_info <= 0;
    end else begin
      window_failure_valid <= 0;
      if (!RX_RESERVATIONS || phy_cancel_src || phy_cfg_src ||
                rx_reserve_request_src || rx_freeze_src || !rx_credit_mask_src[0] ||
                rx_failure_valid_src)
        window_failure_pending <= 0;
      else if (!window_failure_pending && |failed_window_lane) begin
        window_failure_pending <= 1;
        window_failure_crc <= window_crc_lanes[first_failed_lane];
        window_failure_anchor <= rx_ft2_link_src ? ft2_anchor : rx_ev_sync_src[first_failed_lane*64+:64];
        window_failure_terminal <= rx_ft2_link_src ? ft2_terminal[23:0] : ev_last_raw[first_failed_lane*64+:24];
        window_failure_info <= rx_ft2_link_src ? ft2_info : rx_ev_info_src[first_failed_lane*20+:20];
      end else if (window_failure_pending &&
                         (!rx_reservation_enable_src || (TX_LMAC && source_bidir)) &&
                         parser_groups_drained_src && queue_groups_drained_src &&
                         rx_reply_groups_drained_src && rx_reservation_ok_src[0]) begin
        window_failure_valid   <= 1;
        window_failure_pending <= 0;
      end
    end
  end

  assign rx_processing_quiet_queue = queue_lmac_quiet && queue_host_transport_idle;
  // Queued observations can drain before FREEZE completes.
  assign rx_processing_drained_src = queue_groups_drained_src;
  wire local_ports_idle = !SECURITY ||
      (event_bridge_idle && (!(RX_LMAC && TX_LMAC) ||
       (rx_reply_groups_drained_src && !rx_lmac_take_src && !rx_reply_commit_src)));
  assign rx_lmac_quiet_src = queue_lmac_quiet && local_ports_idle &&
        (!(SECURITY && RX_RETAIN_SLOTS) || queue_host_drained_src) && (!SECURITY ||
        (!snapshot_scrub && (!source_destroy || snapshot_destroyed)));

  // Source facts only. In particular, DESTROY must cross before queue SEC
  // or source snapshot erasure can complete; neither is a send prerequisite.
  assign rx_context_drained_source = source_resetn && offer_idle && local_ports_idle &&
        parser_groups_drained_src &&
        (!(SECURITY && RX_RETAIN_SLOTS) || queue_host_drained_src) &&
        !window_failure_pending && !window_failure_valid &&
        rx_reply_groups_drained_src &&
        !phy_cfg_src && !phy_cfg_busy_src && !snapshot_busy;
  assign rx_context_erased_source = rx_context_drained_source && source_destroy &&
        (!SECURITY || (!snapshot_scrub && snapshot_destroyed));
  // The context drain already covers offer_idle and the complete
  // source/host port fence. Only the local queue and scrub add work.
  assign groups_drained_next = RX_RESERVATIONS && !rx_reservation_enable_src &&
          rx_context_drained_source && queue_local_drained && !snapshot_scrub;
endmodule
