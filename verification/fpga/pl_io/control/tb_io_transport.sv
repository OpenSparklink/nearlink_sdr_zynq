// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_io_transport #(
    parameter SECURE = 0,
    parameter PUBLIC_PAIRING = 0,
    parameter LONG_PEER = 0,
    parameter DAC_CHECK = 0,
    parameter FT2_LINK = 0,
    parameter LONG_TX = 0,
    parameter TX_PLAIN_BYTES = 0,
    parameter FT2_PLAIN_BYTES = 251,
    parameter MASK_TAIL = 512,
    parameter FT2_PEER = FT2_LINK,
    parameter RECONFIG = 0,
    parameter TIMED_PHY = 0,
    parameter TIMED_FASTLOCK = 0,
    parameter DMA = 1
);
  wire secure_case = SECURE && !$test$plusargs("plain_access");
  reg s_axi_aclk = 0, l_clk = 0, s_axi_aresetn = 0;
  // Deployed FCLK0 is 83.333 MHz. Legacy short-frame regressions use 50 MHz.
  localparam integer PEER_PLAIN_BYTES = FT2_PEER ? FT2_PLAIN_BYTES : LONG_PEER ? 251 : 4;
  localparam integer LOCAL_PLAIN_BYTES = TX_PLAIN_BYTES ? TX_PLAIN_BYTES : PEER_PLAIN_BYTES;
  localparam EXT_CAP = LONG_TX && FT2_LINK && SECURE ?
      (TIMED_FASTLOCK ? 32'h210000 : 32'h10000) : 0;
  always #((LONG_PEER || RECONFIG || $test$plusargs(
      "ccm_case=resident"
  )) ? 6 : 10)
    s_axi_aclk = !s_axi_aclk;
  reg [1:0] link_rate = 0;
  reg [1:0] ft2_rate;
  initial if (!$value$plusargs("ft2_rate=%d", ft2_rate)) ft2_rate = 1;
  wire pilot4 = $test$plusargs("ft2_pilot4") != 0;
  wire [31:0] ft2_profile = (pilot4 ? 'h200 : 'h100) | (1 << ft2_rate);
  wire [31:0] ft2_link_word = 'h30000000 | (pilot4 << 26) |
       (ft2_rate == 0 ? 'h40000000 : ft2_rate == 2 ? 'h80000000 : 0);
  wire ft2_slot_mode = FT2_PEER && $test$plusargs("ft2_slot");
  localparam integer FT2_SLOT_COMP = -148;
  localparam [23:0] ALT_LID = 24'h529dc3;
  localparam [31:0] ALT_CRC = 32'h005b2649;
  wire terminal_role = $test$plusargs("terminal");
  wire rx_ft1_a2_16_cpu;
  wire rx_ft2_link_cpu, rx_ft2_link_src, rx_ft2_pilot4_src;
  wire [23:0] rx_ft2_lid_cpu;
  wire [31:0] rx_ft2_last32_src;
  wire [1:0] rx_link_rate_src, rx_link_rate_cpu;
  wire [31:0] sps = FT2_PEER ? (16 >> ft2_rate) : link_rate == 3 ? 16 : link_rate == 1 ? 8 : 4;
  wire [31:0] link_profile = FT2_PEER ? ft2_profile : link_rate == 3 ? 3 : link_rate == 1 ? 2 : 4;
  wire [31:0] raw_per_us = link_rate == 0 ? 4 : 16;
  wire [31:0] preamble_samples = link_rate == 1 ? 176 : link_rate == 2 ? 168 : link_rate == 3 ? 192 : 48;
  reg fast_clock = 0;
  reg source_clock_run = 1;
  always #(fast_clock ? 15.625 : 62.5) if (source_clock_run) l_clk = !l_clk;
  reg pair_tick = 0;
  always @(negedge l_clk) pair_tick <= !pair_tick;
  reg select = 0, awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  reg [13:0] awaddr, araddr;
  reg  [31:0] wdata;
  wire [ 3:0] wstrb = 15;
  wire [1:0] awready, wready, bvalid, arready, rvalid;
  wire [1:0] bresp[0:1], rresp[0:1];
  wire [31:0] rdata[0:1];
  wire transport_irq;
  wire [0:0] m_axi_dma_awid;
  wire [31:0] m_axi_dma_awaddr;
  wire [3:0] m_axi_dma_awlen;
  wire [2:0] m_axi_dma_awsize;
  wire [1:0] m_axi_dma_awburst;
  wire [1:0] m_axi_dma_awlock;
  wire [3:0] m_axi_dma_awcache;
  wire [2:0] m_axi_dma_awprot;
  wire [3:0] m_axi_dma_awqos;
  wire m_axi_dma_awvalid;
  wire m_axi_dma_awready;
  wire [0:0] m_axi_dma_wid;
  wire [63:0] m_axi_dma_wdata;
  wire [7:0] m_axi_dma_wstrb;
  wire m_axi_dma_wlast;
  wire m_axi_dma_wvalid;
  wire m_axi_dma_wready;
  wire [0:0] m_axi_dma_bid;
  wire [1:0] m_axi_dma_bresp;
  wire m_axi_dma_bvalid;
  wire m_axi_dma_bready;
  wire [0:0] m_axi_dma_arid;
  wire [31:0] m_axi_dma_araddr;
  wire [3:0] m_axi_dma_arlen;
  wire [2:0] m_axi_dma_arsize;
  wire [1:0] m_axi_dma_arburst;
  wire [1:0] m_axi_dma_arlock;
  wire [3:0] m_axi_dma_arcache;
  wire [2:0] m_axi_dma_arprot;
  wire [3:0] m_axi_dma_arqos;
  wire m_axi_dma_arvalid;
  wire m_axi_dma_arready;
  wire [0:0] m_axi_dma_rid;
  wire [63:0] m_axi_dma_rdata;
  wire [1:0] m_axi_dma_rresp;
  wire m_axi_dma_rlast;
  wire m_axi_dma_rvalid;
  wire m_axi_dma_rready;

  localparam [31:0] DMA_BASE = 32'h10000000;
  reg dma_hold_b = 0, dma_hold_cq_b = 0, dma_fail_read = 0, dma_fail_write = 0;
  axi3_dma_memory #(
      .BASE(DMA_BASE)
  ) dma_memory (
      .clk(s_axi_aclk),
      .resetn(s_axi_aresetn),
      .hold_b(dma_hold_b),
      .hold_cq_b(dma_hold_cq_b),
      .fail_read(dma_fail_read),
      .fail_write(dma_fail_write),
      .*
  );

  integer dma_sq_tail = 0, dma_cq_tail = 0, dma_rx_tail = 0;
  reg [31:0] dma_receipt[0:15];
  wire [257:0] ccm_aes_request;
  wire [130:0] ccm_aes_reply;
  wire sec_entropy_ready;
  reg sec_entropy_valid = 0, sec_entropy_error = 1;
  wire [255:0] sec_entropy_word = 256'h000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f;
  wire sec_tx_job_src;
  wire sec_tx_job_ready_src;
  wire sec_tx_job_reject_src;
  wire sec_tx_cached_src;
  wire sec_tx_cache_slot_src;
  wire [63:0] sec_tx_id_src;
  wire [95:0] sec_tx_ref_src;
  wire [10:0] sec_tx_length_src;
  wire sec_tx_byte_valid_src;
  wire sec_tx_byte_last_src;
  wire [7:0] sec_tx_byte_data_src;
  wire sec_tx_byte_ready_src;
  wire sec_tx_result_valid_src;
  wire sec_tx_result_failed_src;
  wire sec_tx_result_ack_src;
  wire sec_tx_read_src;
  wire [10:0] sec_tx_read_index_src;
  wire sec_tx_read_ready_src;
  wire sec_tx_read_valid_src;
  wire [7:0] sec_tx_read_data_src;
  wire sec_tx_read_accept_src;
  wire sec_tx_access_settled_src;
  wire [720:0] rx_lmac_security_src;
  wire rx_lmac_destroy_src;
  wire rx_reply_groups_drained_src;
  wire rx_groups_drained_src;
  wire rx_processing_drained_src;
  wire rx_processing_quiet_queue;
  wire rx_secure_drained_src, rx_mic_blocked_src, rx_erase_write_src;
  wire [(LONG_TX ? 14 : 11):0] rx_erase_address_src;
  wire [103:0] rx_candidate_meta_src, rx_candidate_restore_src;
  wire rx_retained_schedule_queue;
  wire [2:0] rx_active_slot_queue;
  wire rx_switch_request_queue;
  wire rx_switch_idle_queue;
  wire [2:0] rx_switch_slot_queue;
  wire rx_switch_accept_queue;
  wire rx_context_drained_source;
  wire [63:0] rx_event_epoch_queue;
  wire [63:0] rx_event_end_queue;
  wire rx_slot_request_cpu;
  wire [2:0] rx_slot_op_cpu;
  wire rx_slot_index_cpu;
  wire [31:0] rx_slot_generation_cpu;
  wire rx_slot_ack_cpu;
  wire [1:0] rx_slot_code_cpu;
  wire rx_slot_read_cpu;
  wire [8:0] rx_slot_addr_cpu;
  wire [31:0] rx_slot_data_cpu;
  wire [767:0] rx_slot_snapshot_cpu;
  wire [1:0] rx_slot_held_src;
  wire [1:0] rx_slot_exhausted_src;
  wire [31:0] rx_slot_generation0_src;
  wire [31:0] rx_slot_generation1_src;
  wire rx_slot_published_src;
  wire rx_slot_published_index_src;
  wire rx_slot_oldest_src;
  wire rx_reserve_request_src;
  wire [63:0] rx_lmac_event_end_src;
  wire [3:0] rx_reserve_token_src;
  wire [1:0] rx_reserve_mask_src;
  wire rx_reserve_ready_src;
  wire rx_reserve_done_src;
  wire [3:0] rx_credit_token_queue;
  wire [3:0] rx_credit_token_src;
  wire [1:0] rx_credit_mask_src;
  wire [1:0] rx_reservation_ok_src;
  wire [1:0] rx_observation_retire_src;
  wire rx_retire_ready_src;
  wire rx_retire_done_src;
  wire [1:0] rx_retire_code_src;
  wire [3:0] rx_observation_token_src;
  wire [31:0] rx_observation_window_open_src;
  wire [31:0] rx_observation_window_close_src;
  wire rx_observation_self_src;
  wire rx_failure_valid_src;
  wire rx_failure_crc_src;
  wire [63:0] rx_failure_anchor_src;
  wire [23:0] rx_failure_terminal_low_src;
  wire [19:0] rx_failure_info_src;
  wire [1:0] rx_observation_valid_src;
  wire [10:0] rx_observation_length0_src;
  wire [10:0] rx_observation_length1_src;
  wire [127:0] rx_observation0_src;
  wire [127:0] rx_observation1_src;
  wire rx_freeze_src;
  wire rx_freeze_keep_window_src;
  wire rx_lmac_enable_src;
  wire rx_lmac_reset_src;
  wire rx_lmac_install_src;
  wire rx_lmac_initial_sn_src;
  wire rx_lmac_initial_nesn_src;
  wire rx_lmac_allow_src;
  wire rx_lmac_before_end_src;
  wire [63:0] rx_lmac_connection_src;
  wire rx_lmac_ready_src;
  wire rx_lmac_quiet_src;
  wire [175:0] rx_lmac_state_src;
  wire [79:0] rx_lmac_counters_src;
  wire rx_lmac_bidirectional_src;
  wire [6:0] rx_lmac_event_seed_src;
  wire rx_lmac_reserve_src;
  wire rx_lmac_seal_src;
  wire rx_lmac_prepare_src;
  wire rx_lmac_take_src;
  wire [63:0] rx_lmac_frame_id_src;
  wire [63:0] rx_lmac_take_id_src;
  wire [38:0] rx_lmac_seal_counter_src;
  wire rx_lmac_reserve_accept_src;
  wire rx_lmac_reserve_reject_src;
  wire rx_lmac_reserve_sn_src;
  wire [38:0] rx_lmac_reserve_counter_src;
  wire rx_lmac_seal_accept_src;
  wire rx_lmac_seal_reject_src;
  wire rx_lmac_prepare_accept_src;
  wire rx_lmac_prepare_reject_src;
  wire rx_lmac_take_accept_src;
  wire rx_lmac_take_reject_src;
  wire rx_lmac_current_valid_src;
  wire rx_lmac_current_sn_src;
  wire rx_lmac_lookahead_valid_src;
  wire rx_lmac_lookahead_sn_src;
  wire rx_lmac_expected_nesn_src;
  wire [63:0] rx_lmac_current_id_src;
  wire [63:0] rx_lmac_lookahead_id_src;
  wire rx_lmac_reply_commit_src;
  wire rx_lmac_reply_valid_src;
  wire rx_lmac_reply_nesn_src;
  wire [63:0] rx_lmac_reply_id_src;
  wire rx_reply_bank_queue;
  wire [1:0] rx_reply_prepared_queue;
  wire rx_reply_commit_src;
  wire rx_reply_bank_src;
  wire rx_reply_nesn_src;
  wire [1:0] rx_reply_prepared_src;
  wire [151:0] rx_reply_context_src;
  wire rx_lmac_ack_valid_src;
  wire [63:0] rx_lmac_acked_id_src;
  wire [3:0] rx_transport_publish_valid_src;
  wire [23:0] rx_transport_publish_allow_src;
  wire rx_agg_hdr_valid_src;
  wire [3:0] rx_agg_hdr_lanes_src;
  wire [3:0] rx_agg_hdr_agree_lanes_src;
  wire [3:0] rx_agg_hdr_within24_lanes_src;
  wire [31:0] rx_agg_hdr_sync32_src;
  wire [19:0] rx_agg_hdr_info_src;
  wire rx_agg_body_valid_src;
  wire [3:0] rx_agg_body_ok_lanes_src;
  wire [3:0] rx_agg_body_fail_lanes_src;
  wire [3:0] rx_agg_body_trunc_lanes_src;
  wire [31:0] rx_agg_body_sync32_src;
  wire [19:0] rx_agg_body_info_src;
  wire [23:0] rx_agg_body_sync_low_src;
  wire [23:0] rx_agg_terminal_low_src;
  wire [63:0] now_src, epoch_src, base_src;
  wire [31:0] now32_src, abs_now32_src, base32_src;
  wire [15:0] rx_capacity_drops_src;
  wire rx_fast_permit_cpu, rx_fast_exclusive_cpu, rx_reconfig_permit_cpu;
  wire reservation_enable_src, epoch_valid_src, sample_valid_src, rx_phy_ready_src;
  wire signed [15:0] dac_i, dac_q;
  wire dac_take, dac_last, dac_active;
  wire [16:0] dac_index;
  reg [31:0] fast_iq[0:131071];
  reg fast_play = 0;
  integer fast_index;
  reg loopback = 0, peer_play = 0;
  wire [15:0] physical_i, physical_q;
  sle_phy_dac_boundary boundary (
      .dac_clk(l_clk),
      .resetn(s_axi_aresetn),
      .raw_reset(1'b0),
      .enable_mask(4'b0011),
      .valid_i(pair_tick),
      .valid_q(pair_tick),
      .stream_i(dac_i),
      .stream_q(dac_q),
      .stream_take(dac_take),
      .stream_active(dac_active),
      .dac_i(physical_i),
      .dac_q(physical_q)
  );
  reg [31:0] peer_wave[0:(RECONFIG ? 16384 : (PEER_PLAIN_BYTES+32)*128)-1];
  integer peer_index = 0, peer_count = 0;
  always @(posedge l_clk) if (peer_play && pair_tick) peer_index <= peer_index + 1;
  wire [15:0] adc_i = fast_play ? fast_iq[fast_index][31:16] : peer_play ? peer_wave[peer_index][31:16] : loopback && link_rate == 3 ? physical_i : loopback && dac_take ? dac_i : 0;
  wire [15:0] adc_q = fast_play ? fast_iq[fast_index][15:0] : peer_play ? peer_wave[peer_index][15:0] : loopback && link_rate == 3 ? physical_q : loopback && dac_take ? dac_q : 0;
  wire rx_timed_change_src, rx_timed_legal_cpu, rx_timed_legal_src, rx_timed_ready_src, rx_timed_change_cpu;
  wire [1:0] rx_timed_target_src, rx_timed_target_cpu;
  sle_pl_io_rx_control #(
      .LONG_TX(LONG_TX),
      .FT2_LINK(FT2_LINK),
      .MULTIRATE_RX(1),
      .MULTIRATE_LINK(SECURE),
      .RX_RETAIN_SLOTS(1),
      .RX_RESERVATIONS(1),
      .RX_LMAC(1),
      .TX_LMAC(1),
      .CONTEXT_COUNT(8),
      .RETAINED_IO_ONLY(1),
      .OBJECT_ID_WIDTH(16),
      .GROUP_AGGREGATE(1),
      .BRAM_CONTEXT(1),
      .SECURITY_COUNTERS(SECURE),
      .SECURITY(SECURE),
      .SHARED_AES(SECURE),
      .CHECK_DUPLICATE_IN_HW(0),
      .REPLY_ADMISSION(1)
  ) rx (
      .s_axi_awaddr(awaddr[11:0]),
      .irq(),
      .s_axi_awvalid(awvalid && select == 1),
      .s_axi_awready(awready[1]),
      .s_axi_wdata(wdata),
      .s_axi_wstrb(wstrb),
      .s_axi_wvalid(wvalid && select == 1),
      .s_axi_wready(wready[1]),
      .s_axi_bresp(bresp[1]),
      .s_axi_bvalid(bvalid[1]),
      .s_axi_bready(bready && select == 1),
      .s_axi_araddr(araddr[11:0]),
      .s_axi_arvalid(arvalid && select == 1),
      .s_axi_arready(arready[1]),
      .s_axi_rdata(rdata[1]),
      .s_axi_rresp(rresp[1]),
      .s_axi_rvalid(rvalid[1]),
      .s_axi_rready(rready && select == 1),
      .valid_i(pair_tick),
      .valid_q(pair_tick),
      .data_i(adc_i),
      .data_q(adc_q),
      .actual_enable_mask(4'b0011),
      .fir_active(1'b0),
      .raw_adc_reset(!s_axi_aresetn),
      .rx_diag_hold_src(1'b0),
      .rx_reservation_enable_src(reservation_enable_src),
      .rx_now_src(),
      .rx_epoch_src(epoch_src),
      .rx_source_base_src(base_src),
      .rx_now32_src(now32_src),
      .rx_abs_now32_src(abs_now32_src),
      .rx_base32_src(base32_src),
      .rx_now_valid_src(rx_phy_ready_src),
      .rx_epoch_valid_src(epoch_valid_src),
      .rx_absolute_valid_src(sample_valid_src),
      .rx_publish_valid_src(4'd0),
      .rx_publish_allow_src(200'd0),
      .sec_tx_job_src(sec_tx_job_src),
      .sec_tx_id_src(sec_tx_id_src),
      .sec_tx_ref_src(sec_tx_ref_src),
      .sec_tx_length_src(sec_tx_length_src),
      .sec_tx_byte_valid_src(sec_tx_byte_valid_src),
      .sec_tx_byte_last_src(sec_tx_byte_last_src),
      .sec_tx_byte_data_src(sec_tx_byte_data_src),
      .sec_tx_result_ack_src(sec_tx_result_ack_src),
      .sec_tx_read_src(sec_tx_read_src),
      .sec_tx_read_index_src(sec_tx_read_index_src),
      .sec_tx_read_accept_src(sec_tx_read_accept_src),
      .sec_tx_access_settled_src(sec_tx_access_settled_src),
      .rx_context_erased_source(),
      .rx_freeze_queue(),
      .rx_freeze_keep_window_queue(),
      .owner_epoch_cpu(),
      .owner_epoch_valid_cpu(),
      .rx_absolute_now_src(now_src),
      .rx_ev_header_ok_src(),
      .rx_ev_body_ok_src(),
      .rx_ev_body_fail_src(),
      .rx_ev_truncated_src(),
      .rx_ev_info_src(),
      .rx_ev_sync_src(),
      .rx_tap_byte_valid_src(),
      .rx_tap_byte_data_src(),
      .rx_tap_byte_index_src(),
      .rx_ev_segment_src(),
      .rx_crc32_src(),
      .rx_cancel_src(),
      .rx_gap_src(),
      .rx_ev_terminal_low_src(),
      .rx_diag_progress_src(),
      .rx_diag_queue_src(),
      .rx_diag_frame_src(),
      .rx_diag_length_src(),
      .sec_tx_job_ready_src(sec_tx_job_ready_src),
      .sec_tx_job_reject_src(sec_tx_job_reject_src),
      .sec_tx_cached_src(sec_tx_cached_src),
      .sec_tx_cache_slot_src(sec_tx_cache_slot_src),
      .sec_tx_byte_ready_src(sec_tx_byte_ready_src),
      .sec_tx_result_valid_src(sec_tx_result_valid_src),
      .sec_tx_result_failed_src(sec_tx_result_failed_src),
      .sec_tx_read_ready_src(sec_tx_read_ready_src),
      .sec_tx_read_valid_src(sec_tx_read_valid_src),
      .sec_tx_read_data_src(sec_tx_read_data_src),
      .*
  );
  sle_io_transport #(
      .LONG_TX(LONG_TX),
      .DMA_MASTER(DMA),
      .FT2_LINK(FT2_LINK),
      .TIMED_PHY_ENABLE(TIMED_PHY),
      .TIMED_FASTLOCK(TIMED_FASTLOCK),
      .MULTIRATE_RX(1),
      .MULTIRATE_LINK(SECURE),
      .SECURITY_DATAPATH(SECURE),
      .SYNTH_RO(0),
      .SELF_MASK_TAIL_PAIRS(MASK_TAIL)
  ) io (
      .irq(transport_irq),
      .fastlock_select_owned(),
      .fastlock_select_slot(),
      .s_axi_awaddr(awaddr),
      .s_axi_awvalid(awvalid && select == 0),
      .s_axi_awready(awready[0]),
      .s_axi_wdata(wdata),
      .s_axi_wstrb(wstrb),
      .s_axi_wvalid(wvalid && select == 0),
      .s_axi_wready(wready[0]),
      .s_axi_bresp(bresp[0]),
      .s_axi_bvalid(bvalid[0]),
      .s_axi_bready(bready && select == 0),
      .s_axi_araddr(araddr),
      .s_axi_arvalid(arvalid && select == 0),
      .s_axi_arready(arready[0]),
      .s_axi_rdata(rdata[0]),
      .s_axi_rresp(rresp[0]),
      .s_axi_rvalid(rvalid[0]),
      .s_axi_rready(rready && select == 0),
      .source_resetn(rx.source_resetn),
      .clock_fault_cpu(rx.clock_timeout_cpu),
      .dac_tick(pair_tick),
      .other_take(1'b0),
      .tx_fence_src(1'b0),
      .*
  );
  reg peer_load = 0, peer_byte_valid = 0, peer_prepare = 0, peer_fire = 0;
  reg [8:0] timed_peer_sequence = 0;
  wire [8:0] peer_sequence = TIMED_PHY ? timed_peer_sequence : 9'h010;
  reg [7:0] peer_byte;
  reg corrupt_tag;
  reg [63:0] peer_ccm_short;
  localparam [63:0] PEER_CCM_WIRE = 64'h45669967aeb4b42e;
  initial peer_ccm_short = PEER_CCM_WIRE;
  reg [7:0] peer_ccm_251[0:254];
  if (LONG_PEER) begin
    initial $readmemh("peer_ccm_251.mem", peer_ccm_251);
  end
  reg [7:0] golden[0:3302];  // RX peer counter 0, TX current 0, TX lookahead 1.
  if (DAC_CHECK) begin
    initial
      $readmemh(
          $test$plusargs(
              "terminal"
          ) ? "terminal.mem" : "gateway.mem",
          golden,
          0,
          PEER_PLAIN_BYTES + 2 * LOCAL_PLAIN_BYTES + 12 - 1
      );
  end
  reg [10:0] peer_length;
  wire peer_ft2 = FT2_PEER || (RECONFIG && rx_ft2_link_cpu);
  wire [4:0] peer_ft1_status, peer_ft2_status;
  wire [31:0] peer_ft1_iq, peer_ft2_iq;
  wire [4:0] peer_status = peer_ft2 ? peer_ft2_status : peer_ft1_status;
  wire peer_ready = peer_status[4], peer_loaded = peer_status[3], peer_prepared = peer_status[2];
  wire peer_valid = peer_status[1], peer_last = peer_status[0];
  wire [31:0] peer_iq = peer_ft2 ? peer_ft2_iq : peer_ft1_iq;
  if (FT2_PEER || RECONFIG) begin : ft2_peer
    wire [1:0] banks;
    assign peer_ft2_status[2] = banks[0];
    sle_phy_ft2_tx peer (
        .rate(ft2_rate),
        .load_factory(1'b0),
        .load_pilot4(pilot4),
        .clk(s_axi_aclk),
        .rst(!s_axi_aresetn),
        .cancel(1'b0),
        .abort_run(1'b0),
        .retain_prepared(1'b0),
        .load_begin(peer_load && peer_ft2),
        .load_bank(1'b0),
        .load_connect(1'b1),
        .load_crc32(1'b0),
        .load_lid(RECONFIG && !TIMED_PHY ? ALT_LID : 24'h66a275),
        .load_crc_init(RECONFIG && !TIMED_PHY ? ALT_CRC[23:0] : 24'h551234),
        .load_white_seed(7'd77),
        .load_length(peer_length),
        .load_info({peer_length, peer_length == 0 ? 9'h004 : peer_sequence}),
        .s_valid(peer_byte_valid && peer_ft2),
        .s_ready(peer_ft2_status[4]),
        .s_byte(peer_byte),
        .loaded(peer_ft2_status[3]),
        .prepare(peer_prepare && peer_ft2),
        .fire(peer_fire && peer_ft2),
        .fire_bank(1'b0),
        .fire_flip(1'b0),
        .prepared_banks(banks),
        .m_valid(peer_ft2_status[1]),
        .m_ready(1'b1),
        .m_i(peer_ft2_iq[31:16]),
        .m_q(peer_ft2_iq[15:0]),
        .m_last(peer_ft2_status[0])
    );
  end
  if (!FT2_PEER) begin : ft1_peer
    sle_phy_tx_frame_chain #(
        .MULTIRATE(1)
    ) peer (
        .fire_rate(link_rate == 3 ? 2'd0 : link_rate),
        .clk(s_axi_aclk),
        .rst(!s_axi_aresetn),
        .cancel(1'b0),
        .abort_run(1'b0),
        .retain_prepared(1'b0),
        .load_begin(peer_load && !peer_ft2),
        .load_bank(1'b0),
        .load_connect(1'b1),
        .load_length(peer_length),
        .load_lid(24'h66a275),
        .load_white_seed(7'd77),
        .load_crc32(1'b0),
        .load_crc_init(32'ha1551234),
        .load_info({peer_length, peer_length == 0 ? 9'h004 : peer_sequence}),
        .s_valid(peer_byte_valid && !peer_ft2),
        .s_ready(peer_ft1_status[4]),
        .s_byte(peer_byte),
        .loaded(peer_ft1_status[3]),
        .prepare(peer_prepare && !peer_ft2),
        .fire(peer_fire && !peer_ft2),
        .fire_bank(1'b0),
        .fire_flip(1'b0),
        .prepared(peer_ft1_status[2]),
        .m_valid(peer_ft1_status[1]),
        .m_ready(1'b1),
        .m_i(peer_ft1_iq[31:16]),
        .m_q(peer_ft1_iq[15:0]),
        .m_last(peer_ft1_status[0])
    );
  end
  always @(posedge s_axi_aclk)
    if (peer_valid) begin
      peer_wave[peer_count] <= peer_iq;
      if (!peer_ft2 && link_rate == 3) begin
        for (int phase = 1; phase < 4; phase++) peer_wave[peer_count+phase] <= peer_iq;
        peer_count <= peer_count + 4;
      end else peer_count <= peer_count + 1;
    end
  integer first_take, last_take, first_take_count, takes = 0;
  reg [31:0] first_iq, access_sync, access_last;
  wire witness_valid;
  wire [10:0] witness_length;
  wire [7:0] witness_data;
  reg [10:0] witness_address = 0;
  reg witness_pop = 0;
  if (DAC_CHECK && !FT2_PEER) begin : dac_witness
    sle_phy_rx_frame_chain #(
        .MULTIRATE(1),
        .IQ_SMOOTH(1)
    ) monitor (
        .clk(l_clk),
        .rst(!s_axi_aresetn),
        .cancel(1'b0),
        .admission(1'b1),
        .cfg_load(rx.phy_cfg_src && !rx_ft2_link_src),
        .cfg_rate(link_rate),
        .cfg_factory(1'b0),
        .cfg_seed(7'd77),
        .cfg_connect(1'b1),
        .cfg_lid(24'h66a275),
        .cfg_crc32(1'b0),
        .cfg_crc_init(32'ha1551234),
        .s_valid(pair_tick && !rx_ft2_link_src),
        .s_i(dac_take ? dac_i : 16'd0),
        .s_q(dac_take ? dac_q : 16'd0),
        .s_sample(now_src),
        .frame_valid(witness_valid),
        .frame_ready(witness_pop),
        .frame_length(witness_length),
        .rd_addr(witness_address),
        .rd_data(witness_data)
    );
  end
  task check_dac_frame(input integer offset, wire_bytes = 255);
    if (!witness_valid || witness_length !== wire_bytes)
      $fatal(
          1,
          "DAC frame did not pass header/payload CRC: %b length %d",
          witness_valid,
          witness_length
      );
    for (integer i = 0; i < wire_bytes; i++) begin
      @(negedge l_clk);
      witness_address = i;
      @(negedge l_clk);
      if (witness_data !== golden[offset+i])
        $fatal(
            1,
            "DAC frame ciphertext/MIC byte %d: got %h wanted %h",
            i,
            witness_data,
            golden[offset+i]
        );
    end
    witness_pop = 1;
    @(negedge l_clk);
    witness_pop = 0;
    if (link_rate == 3 && (last_take - first_take + 1 != (wire_bytes + 11) * 128 + 224 ||
        takes - first_take_count != last_take - first_take + 1))
      $fatal(1, "1M A2 physical DAC waveform length: first=%0d last=%0d", first_take, last_take);
    $display("PASS actual DAC: %0d protected wire bytes, counter %0d, TX direction %0d",
             witness_length, offset / wire_bytes - 1, !terminal_role);
  endtask
  task generate_peer(input integer wire_bytes = secure_case ? PEER_PLAIN_BYTES + 4 : 4);
    begin
      @(negedge s_axi_aclk);
      peer_length = wire_bytes;
      peer_load   = 1;
      @(negedge s_axi_aclk);
      peer_load = 0;
      for (integer i = 0; i < peer_length; i++) begin
        wait (peer_ready);
        peer_byte_valid = 1;
        if (wire_bytes == 4) peer_byte = 8'h51 + i;
        else begin
          peer_byte = DAC_CHECK ? golden[i] : LONG_PEER ? peer_ccm_251[i] : peer_ccm_short[i*8+:8];
          if (corrupt_tag && i == wire_bytes - 1) peer_byte ^= 8'h01;
        end
        @(negedge s_axi_aclk);
      end
      peer_byte_valid = 0;
      wait (peer_loaded);
      @(negedge s_axi_aclk);
      peer_prepare = 1;
      @(negedge s_axi_aclk);
      peer_prepare = 0;
      wait (peer_prepared);
      @(negedge s_axi_aclk);
      peer_fire = 1;
      @(negedge s_axi_aclk);
      peer_fire = 0;
      wait (peer_valid && peer_last);
      @(negedge s_axi_aclk);
    end
  endtask
  integer target_time, open_at, end_at;
  integer planned_origin = 0;
  task play_peer;
    wait (abs_now32_src == open_at);
    @(negedge l_clk);
    peer_play = 1;
    wait (peer_index == peer_count);
    @(negedge l_clk);
    peer_play = 0;
  endtask
  task wr(input [13:0] addr, input [31:0] data, input [1:0] expected_resp = 0);
    begin
      @(negedge s_axi_aclk);
      awaddr  = addr;
      wdata   = data;
      awvalid = 1;
      do @(posedge s_axi_aclk); while (!awready[select]);
      @(negedge s_axi_aclk);
      awvalid = 0;
      wvalid  = 1;
      do @(posedge s_axi_aclk); while (!wready[select]);
      @(negedge s_axi_aclk);
      wvalid = 0;
      bready = 1;
      do @(posedge s_axi_aclk); while (!bvalid[select]);
      if (bresp[select] !== expected_resp)
        $fatal(
            1,
            "write %h data %h resp %d state %d permit %b",
            addr,
            data,
            bresp[select],
            io.state,
            rx_reconfig_permit_cpu
        );
      @(negedge s_axi_aclk);
      bready = 0;
    end
  endtask
  task rd(input [13:0] addr, output [31:0] data);
    begin
      @(negedge s_axi_aclk);
      araddr  = addr;
      arvalid = 1;
      do @(posedge s_axi_aclk); while (!arready[select]);
      @(negedge s_axi_aclk);
      arvalid = 0;
      rready  = 1;
      do @(posedge s_axi_aclk); while (!rvalid[select]);
      data = rdata[select];
      if (rresp[select] !== 0) $fatal(1, "read %h", addr);
      @(negedge s_axi_aclk);
      rready = 0;
    end
  endtask
  reg [31:0] value;
  task expect_word(input [13:0] addr, input [31:0] expected);
    begin
      rd(addr, value);
      if (value !== expected) $fatal(1, "addr %h got %h expected %h", addr, value, expected);
    end
  endtask
  task expect_irq_pending(input [31:0] pending);
    expect_word('h05c, pending);
    if (transport_irq !== (pending != 0))
      $fatal(1, "transport IRQ=%b with pending %h", transport_irq, pending);
  endtask
  integer token = 0, rx_token = 0, modifying_token = 0;
  task poll(input [13:0] addr, input [31:0] mask, expected);
    begin
      for (integer i = 0; i < 90000; i++) begin
        rd(addr, value);
        if ((value & mask) === expected) return;
      end
      $fatal(1, "poll %h got %h expected %h cmd %d state %d execution %d coord %d", addr, value,
             expected, token, io.state, io.execution, io.coordinator.state);
    end
  endtask
  task rx_command(input [7:0] op, input [7:0] code = 0);
    begin
      rx_token++;
      wr('h010, (rx_token << 8) | op);
      poll(8, 1, 0);
      expect_word(12, (rx_token << 8) | code);
    end
  endtask
  localparam [63:0] EPOCH = 64'h123456789abc0011;
  task configure_rx(input bit connected);
    begin
      select = 1;
      wr('h01c, 1);
      wr('h014, EPOCH[31:0] - (link_rate == 3 && !connected));
      wr('h018, EPOCH[63:32]);
      rx_command(1);
      if (link_rate == 3) poll(8, 'h78, 'h78);
      else if (link_rate != 0) poll(8, 'h38, 'h38);
      if (link_rate == 3 && connected && !FT2_PEER) begin
        poll(8, 'h9000, 'h9000);
        wr('h07c, 'h2c66a275, 2);  // Requires CONNECT, CRC24, no FT2 rate bits.
        wr('h07c, 'h2f66a275, 2);
        wr('h07c, 'h6d66a275, 2);
      end
      wr('h07c,
         (connected ? 'h0166a275 : 'hffffff) |
                   (FT2_PEER && connected ? ft2_link_word : (connected && link_rate != 0 ? 'h20000000 : 0) |
                               (32'(link_rate) << 26)));
      wr('h080, connected ? 'ha1551234 : 'h00555555);
      wr('h078, 77);
      rx_command(6);
      if (link_rate == 3 && connected && !FT2_PEER) poll('h020, 'hf00000, 'hb00000);
      select = 0;
      wait (rx.phy_ready_src);
      if (SECURE) begin
        // Both the vault and RX cache physically scrub after global reset.
        // BIND waits for both independent completions.
        poll('h40c, 1, 0);
        repeat (16384) begin
          @(posedge l_clk);
          if (io.quiet_sync[1] && io.epoch_sync[1]) break;
        end
        if (!io.quiet_sync[1] || !io.epoch_sync[1])
          $fatal(
              1,
              "bind quiet=%b epoch=%b queue=%b crypto=%b scrub=%b host=%b",
              io.quiet_sync,
              io.epoch_sync,
              rx.queue_lmac_quiet,
              rx.i_phy_queue.crypto_idle,
              rx.i_phy_queue.scrub_busy,
              rx.queue_host_transport_idle
          );
      end
    end
  endtask
  reg [31:0] desc[0:516];
  task dma_begin;
    if (!io.dma_enable) begin
      dma_reset_rings();
      wr('h60c, DMA_BASE);
      wr('h604, 1);
      poll('h608, 1, 1);
    end
  endtask
  task start_command(input integer words);
    integer n;
    begin
      dma_begin();
      n = desc[0] == 'h32464c53 ? int'(desc[2][26:16]) : 0;
      token++;
      dma_submit(1, words - (n + 3) / 4, n);
    end
  endtask
  task finish_command(input integer expected);
    begin
      dma_get_cq(1);
      if (dma_receipt[1] !== token || dma_receipt[2] !== expected)
        $fatal(
            1,
            "DMA CMD seq=%h token=%h status=%h expected=%d flags=%h magic=%h",
            dma_receipt[1],
            token,
            dma_receipt[2],
            expected,
            desc[1],
            desc[0]
        );
      value = dma_receipt[2];
      if (value !== expected)
        $fatal(
            1,
            "cmd %d magic %h flags %h code %d expected %d bound %b quiet %b",
            token,
            desc[0],
            desc[1],
            value,
            expected,
            io.bound,
            io.tx_quiet
        );
      if (expected == 0 &&
          (desc[0] == 'h32534c53 || desc[0] == 'h32434c53 || desc[0] == 'h32464c53 || desc[0] == 'h32454c53 ||
           (desc[0] == 'h324b4c53 && (desc[1] & 'hff) >= 1 && (desc[1] & 'hff) <= 3)))
        modifying_token = token;
    end
  endtask
  task submit(input integer words, input integer expected = 0);
    start_command(words);
    finish_command(expected);
  endtask
  task put_context(input integer slot_id, conn, input bit connected, input integer max_wire = 255,
                   input bit protect = 0, preserve = 0, input integer expected = 0,
                   input logic [23:0] lid = connected ? 24'h66a275 : 24'hffffff,
                   input logic [31:0] crc = connected ? 32'ha1551234 : 32'h00555555,
                   input bit security_gateway = 0, input logic [38:0] rx_seed = 0,
                   input logic [38:0] tx_seed = 0, input integer tx_wire = max_wire);
    begin
      desc[0] = 'h32434c53;
      desc[1] = slot_id | (security_gateway << 10) | (protect << 8) | (preserve << 7);
      desc[2] = (max_wire << 16) | conn;
      desc[3] = {8'd0, lid};
      desc[4] = crc;
      desc[5] = ((125 * raw_per_us) << 16) |
                (io.bound_ft2 ? ft2_slot_mode ? 2000 : 0 : 100 * raw_per_us);
      desc[6] = (tx_wire << 16) | {18'd0, rx_seed[38:32], tx_seed[38:32]};
      desc[7] = 'h10010 + slot_id;
      desc[8] = rx_seed[31:0];
      desc[9] = tx_seed[31:0];
      submit((rx_seed | tx_seed) != 0 ? 10 : 8, expected);
    end
  endtask
  task start_frame(input bit bank, connected, empty, input integer tag, n);
    begin
      desc[0] = 'h32464c53;
      desc[1] = bank | (connected << 1) | (empty << 3);
      desc[2] = tag | (empty ? 0 : n << 16);
      desc[3] = empty ? 4 : connected ? (n << 9) : ((n << 12) | 3);
      for (int i = 0; !empty && i < (n + 3) / 4; i++) desc[4+i] = 'h54535251 + i;
      start_command(empty ? 4 : 4 + (n + 3) / 4);
    end
  endtask
  task put_frame(input bit bank, connected, empty, input integer tag, input integer n = 4,
                 expected = 0);
    start_frame(bank, connected, empty, tag, n);
    finish_command(expected);
  endtask
  task put_event(input integer act, tag, input bit lookahead, input integer seed = 77, expected = 0,
                 input bit reuse_prepared = 0);
    begin
      // Cold preparation encodes both banks. The replay and the following
      // reply reuse them, so give those commands just one slot of lead.
      integer lead_us;
      lead_us = TX_PLAIN_BYTES ? (reuse_prepared ? 125 : 1000) : DAC_CHECK ? 600 : 225;
      target_time = planned_origin == 0 ? abs_now32_src + lead_us * raw_per_us : planned_origin;
      // The last peer DAC sample is aligned for the gateway run and one
      // native sample past a decimation point for the terminal run.
      if (link_rate == 3 && act == 2)
        target_time += (base32_src - target_time + 1 + int'(terminal_role)) & 3;
      open_at = act == 2 ? target_time : target_time + 30;
      end_at = target_time + 650 * raw_per_us +
          (DAC_CHECK ? (TIMED_PHY ? PEER_PLAIN_BYTES + 4 : 255) * 8 * sps : 0);
      if (act == 2) end_at += (PEER_PLAIN_BYTES - 4) * 8 * sps;
      // Use the actual asymmetric long DATA grant. Five peer slots
      // plus the local 4M 16:1 frame, two PSK symbols and the 125 us gap.
      if (TX_PLAIN_BYTES) begin
        end_at = target_time + 625 * raw_per_us +
            ((io.transmitter.bank_samples[0] - 77 + 8 + 2000 + 1999) / 2000) * 2000;
      end
      desc[0] = 'h32454c53;
      desc[1] = io.active_slot | (tag << 16) | (act << 3) | (1 << 10) | (lookahead << 11) |
                ((act == 2 && ft2_slot_mode) << 12);
      desc[2] = (seed << 16) | (TX_PLAIN_BYTES ? seed : 77);
      desc[3] = (lookahead ? 'h220000 : 0) | 'h21;
      desc[4] = open_at;
      desc[5] = target_time + (1450 * raw_per_us / 4);
      desc[6] = act == 2 ? ft2_slot_mode ? FT2_SLOT_COMP : 0 : target_time;
      desc[7] = target_time - 200;
      desc[8] = end_at;
      desc[9] = preamble_samples << 16;
      submit(10, expected);
    end
  endtask
  task end_binding(input integer expected = 0);
    if (io.dma_enable) begin
      wr('h604, 0);
      poll('h608, 5, 4);
    end
    token++;
    wr('h088, token);
    poll('h06c, -1, token);
    expect_word('h070, expected);
    expect_word('h0d8, expected != 0);
    if (!expected) begin
      expect_word('h0e4, 1);
      modifying_token = 0;
    end
  endtask
  task ctl(input integer op, tag, index, input integer expected = 0);
    desc[0] = 'h324b4c53;
    desc[1] = op | (index << 11);
    desc[2] = tag;
    desc[3] = 0;
    submit(4, expected);
  endtask
  reg [31:0] receipt[0:7];
  task get_result(input integer kind);
    dma_get_cq(kind);
    for (integer i = 0; i < 8; i++) receipt[i] = dma_receipt[4+i];
    if (!receipt[7][15:0] || dma_receipt[1] !== {16'd0,receipt[7][15:0]} ||
        receipt[0][27:26] !== kind-2)
      $fatal(1, "CQ identity %h kind %h sequence %h", dma_receipt[1], receipt[0], receipt[7]);
  endtask
  task check_rx_slot(input integer n);
    if (dma_receipt[2] !== {1'b1,3'd0,dma_rx_tail[3:0],10'd0,receipt[6][31],1'b0,
                            dma_receipt[2][11], n[10:0]} ||
        dma_receipt[3][19:0] !== receipt[6][19:0] || receipt[1] !== receipt[2] ||
        receipt[5][15:0] !== io.final_gen_cpu[receipt[6][31]][15:0])
      $fatal(1, "RX slot or PHY metadata %h %h", dma_receipt[2], dma_receipt[3]);
    expect_word('h624, (dma_rx_tail + 1) & 31);
    expect_word('h1bc, 1);
  endtask
  task release_rx_slot;
    dma_rx_tail = (dma_rx_tail + 1) & 31;
    wr('h620, dma_rx_tail);
    expect_word('h620, dma_rx_tail);
  endtask
  integer peer_first_sample, peer_last_sample;
  always @(posedge l_clk)
    if (peer_play && pair_tick) begin
      if (peer_index == 0) peer_first_sample = abs_now32_src;
      if (peer_index == peer_count - 1) peer_last_sample = abs_now32_src;
    end
  always @(posedge l_clk)
    if (dac_take) begin
      if (dac_index == 0) begin
        first_take = abs_now32_src;
        first_take_count = takes;
      end
      last_take = abs_now32_src;
      takes++;
    end
  task event_result(input integer tag, input bit scheduled, input integer selected = -1);
    begin
      if (TX_PLAIN_BYTES && scheduled) begin
        while ($signed(
            target_time - abs_now32_src
        ) > 0) begin
          @(negedge l_clk);
          if (dac_take && $signed(target_time - abs_now32_src) > 0)
            $fatal(1, "early long DATA take");
        end
      end
      poll('h12c, 3, 2);
      get_result(2);
      if(receipt[0]!==('hf0000000|tag) || receipt[3]!==first_take || receipt[4]!==last_take ||
      (scheduled && first_take!=target_time))
        $fatal(
            1,
            "event %h first %h last %h target %h",
            receipt[0],
            receipt[3],
            receipt[4],
            target_time
        );
      if (selected >= 0 && receipt[5] !== selected)
        $fatal(1, "event %d selected frame %h expected %h", tag, receipt[5], selected);
    end
  endtask
  integer seal_jobs = 0;
  // These long DATA events stay in the same slot with both banks sealed.
  // A hop alone must not read the payload or rerun the Polar encoder.
  always @(posedge s_axi_aclk)
    if (TX_PLAIN_BYTES && io.loading_event && io.state == io.BANK_LOAD)
      $fatal(1, "sealed FT2 bank reloaded on hop");
  always @(posedge io.was_prepared)
    if (TX_PLAIN_BYTES)
      $display(
          "FT2 cached event %0d seed=%0d prepare=%0d samples",
          io.event_tag,
          io.tx_seed,
          io.prepared_at - io.accepted
      );
  integer ft2_peer_first, ft2_peer_last, ft2_rx_center, ft2_prior_takes;
  integer ft2_stream_fd, ft2_frames, ft2_peer_fd;
  if (FT2_PEER || TIMED_PHY) begin : waveform_witness
    reg capture;
    reg [31:0] position;
    reg last;
    initial ft2_peer_fd = $fopen("peer.iq", "w");
    always @(posedge l_clk) begin
      if (pair_tick && peer_play) begin
        if (peer_index == 0) ft2_peer_first = abs_now32_src;
        if (peer_index == peer_count - 1) ft2_peer_last = abs_now32_src;
        $fdisplay(ft2_peer_fd, "%0d %0d", $signed(adc_i), $signed(adc_q));
      end
      if (rx.ft2_frame_done) ft2_rx_center = base32_src + rx_ft2_last32_src;
      capture <= dac_take;
      position <= dac_index;
      last <= dac_last;
    end
    initial ft2_frames = 0;
    always @(negedge l_clk)
      if (capture && rx_ft2_link_src) begin
        if (position == 0) begin
          ft2_frames++;
          ft2_stream_fd = $fopen($sformatf("dac%0d.iq", ft2_frames), "w");
        end
        $fdisplay(ft2_stream_fd, "%0d %0d", $signed(physical_i), $signed(physical_q));
        if (last) $fclose(ft2_stream_fd);
      end
  end
  task receive_result(input integer tag, input bit connected, input bit authenticated = secure_case,
                      input logic [7:0] tx_counter_high = 0, input bit expect_reply = 1,
                      input logic [39:0] rx_counter_after = 40'd1,
                      input logic [15:0] expected_ack_id = 16'h21);
    integer plain_bytes, wire_bytes, group_start, reply_time;
    reg [7:0] expected_byte;
    begin
      plain_bytes = authenticated ? PEER_PLAIN_BYTES : 4;
      wire_bytes  = plain_bytes + (authenticated ? 4 : 0);
      get_result(3);
      if (receipt[0][27:0] !== ('h04000000 | tag) || !receipt[0][28] || receipt[6][30:20] !== plain_bytes)
        $fatal(1, "RX descriptor %h %h", receipt[0], receipt[6]);
      reply_time = authenticated ? peer_last_sample + 125 * raw_per_us :
                   base32_src + receipt[1] + (64 + wire_bytes * 8 + 24) * sps + 125 * raw_per_us;
      if (connected && authenticated && expect_reply && !peer_ft2 &&
          (link_rate == 1 || link_rate == 2)) begin
        // FT1 has four parser phases per symbol. At 8 SPS only even
        // epoch-relative tags reach the lanes; at 4 SPS every tag does.
        // IQ_SMOOTH already tags the centre sample. The first sync decision
        // rounds up to this grid, the final sample of the 2-symbol ramp
        // rounds down. Thus the tail from the header-derived end spans
        // 2*sps - stride samples (14 or 7), independent of launch phase.
        integer stride, sync_start, sync_tag, frame_samples;
        stride = sps / 4;
        sync_start = peer_first_sample - base32_src + preamble_samples;
        sync_tag = (sync_start + stride - 1) & ~(stride - 1);
        frame_samples = preamble_samples + ((wire_bytes + 11) * 8 + 2) * sps;
        if (receipt[1] !== sync_tag || peer_last_sample - peer_first_sample + 1 !== frame_samples)
          $fatal(1, "FT1 sync %0d expected %0d; peer samples %0d expected %0d", receipt[1],
                 sync_tag, peer_last_sample - peer_first_sample + 1, frame_samples);
        reply_time = base32_src + ((peer_last_sample - base32_src) & ~(stride - 1)) +
                     125 * raw_per_us;
      end
      if (connected && authenticated && link_rate == 3) begin
        // The protected raw-DAC IFS starts one symbol plus the Gaussian
        // tail after the CRC decision. Use the RX chain's latched last bit.
        reply_time = base32_src + access_sync + 24'(access_last - access_sync) + 16 + 28 + 2000;
        if (expect_reply && ((peer_last_sample - base32_src) & 3) != int'(terminal_role))
          $fatal(1, "1M A2 stimulus did not exercise the requested decimation phase");
        if (expect_reply && first_take != peer_last_sample + 2000 - int'(terminal_role))
          $fatal(
              1, "1M A2 reply phase: first DAC=%0d last peer DAC=%0d", first_take, peer_last_sample
          );
      end
      if (ft2_slot_mode && connected) begin
        group_start = base32_src + receipt[1] - preamble_samples + FT2_SLOT_COMP;
        reply_time  = group_start + ((reply_time - group_start + 1999) / 2000) * 2000;
      end
      if(connected && (receipt[5][31:16]!==expected_ack_id || receipt[0][31] !== (expected_ack_id != 0) ||
      {receipt[4],receipt[3]}!==64'd1 || (expect_reply && first_take!==reply_time)))
        $fatal(
            1,
            "conditional reply tag/seq %h %h %h anchor %d take %d expected %d",
            receipt[5],
            receipt[4],
            receipt[3],
            receipt[1],
            first_take,
            reply_time
        );
      if (FT2_PEER && connected) begin
        if (ft2_peer_last-ft2_peer_first+1 != peer_count || ft2_rx_center != ft2_peer_last-10*sps ||
            first_take < ft2_peer_last+2000 || (!ft2_slot_mode && first_take != ft2_peer_last+2000))
          $fatal(1, "FT2 physical frame boundary");
        $display(
            "FT2 peer DAC first=%d nominal end=%d actual last=%d RX final centre=%d response first DAC=%d",
            ft2_peer_first, ft2_peer_last - 9 * sps, ft2_peer_last, ft2_rx_center, first_take);
        if (ft2_slot_mode)
          $display(
              "PASS FT2 first DAC=%0d grid origin=%0d slot=2000 IFS=%0d comp=%0d",
              first_take,
              group_start,
              first_take - ft2_peer_last,
              FT2_SLOT_COMP
          );
      end
      if (connected && link_rate == 3 && !FT2_PEER) begin
        if (receipt[1] !== access_sync || access_sync[1:0] !== 0 ||
            24'(access_last - access_sync) !== 24'((63 + wire_bytes * 8 + 24) * 16) ||
            peer_last_sample - peer_first_sample + 1 != (wire_bytes + 11) * 128 + 224)
          $fatal(
              1,
              "1M A2 native RX tags or peer duration: %0d %0d %0d %0d",
              receipt[1],
              access_sync,
              access_last,
              peer_last_sample - peer_first_sample + 1
          );
      end
      if (authenticated) begin
        if (receipt[7][31:28] !== 4'h2)
          $fatal(1, "missing authenticated peer receipt %h", receipt[7]);
        if (dma_receipt[12] !== rx_counter_after[31:0] ||
            dma_receipt[14] !== {1'b1, 15'd0, tx_counter_high, rx_counter_after[39:32]})
          $fatal(1, "authenticated CQ counters");
        if (rx_lmac_counters_src[39:0] !== rx_counter_after)
          $fatal(1, "authenticated RX counter %h", rx_lmac_counters_src[39:0]);
      end
      check_rx_slot(plain_bytes);
      if (dma_receipt[2][11] !== connected ||
          dma_memory.mem[10240+dma_rx_tail[3:0]*512] !== 'h54535251)
        $fatal(1, "RX payload or connected flag");
      for (int i = 4; i < plain_bytes; i++) begin
        if (i % 4 == 0) value = dma_memory.mem[10240+dma_rx_tail[3:0]*512+i/4];
        expected_byte = 8'h51 + i;
        if (value[(i%4)*8+:8] !== expected_byte)
          $fatal(
              1, "RX plaintext byte %0d expected %h, got %h", i, expected_byte, value[(i%4)*8+:8]
          );
      end
      release_rx_slot();
    end
  endtask
  function automatic [31:0] payload_word(input integer index);
    payload_word = (32'h7fa43719 * index) ^ 32'h41c93512;
    if (index == 511) payload_word[31:24] = 0;
  endfunction
  task max_frame_loopback;
    integer seqno, gen, index;
    begin
      wr('h128, 3);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      put_context(0, 71, 1, 2047);
      desc[0] = 'h32464c53;
      desc[1] = 2;
      desc[2] = (2047 << 16) | 'h21;
      desc[3] = 2047 << 9;
      for (integer i = 0; i < 512; i++) desc[4+i] = payload_word(i);
      submit(516);
      @(negedge s_axi_aclk);
      io.next_seq = 16'hffff;
      target_time = abs_now32_src + 3500;
      end_at = target_time + 67500;
      desc[0] = 'h32454c53;
      desc[1] = (90 << 16) | (1 << 10) | 8;
      desc[2] = 77 | (77 << 16);
      desc[3] = 'h21;
      desc[4] = target_time + 30;
      desc[5] = end_at - 1;
      desc[6] = target_time;
      desc[7] = target_time - 100;
      desc[8] = end_at;
      desc[9] = preamble_samples << 16;
      loopback = 1;
      submit(10);
      wait (abs_now32_src == end_at);
      loopback = 0;
      event_result(90, 1);
      if (receipt[7][15:0] !== 16'hffff) $fatal(1, "sequence before wrap");
      get_result(3);
      if (receipt[7][15:0] !== 1) $fatal(1, "sequence after wrap");
      seqno = receipt[7][15:0];
      gen   = receipt[5][15:0];
      index = receipt[6][31];
      if (receipt[6][30:20] !== 2047 || receipt[0][28] !== 1'b1)
        $fatal(1, "maximum RX length %h", receipt[6]);
      check_rx_slot(2047);
      if (dma_receipt[2][11] !== 1) $fatal(1, "RX link type");
      for (integer i = 0; i < 512; i++)
      if (dma_memory.mem[10240+dma_rx_tail[3:0]*512+i] !== payload_word(i))
        $fatal(1, "2047-byte payload word %d", i);
      release_rx_slot();
      // Obsolete manual commands cannot fetch, unlink or release any slot.
      for (int op = 4; op <= 9; op++) ctl(op, seqno | ((gen + 1) << 16), index, 4);
      expect_word('h0a0, 0);
      expect_word('h0a4, 0);
      ctl(2, 'h21, 0);
      ctl(1, 'h10, 0);
      end_binding();
      $display("PASS 2047-byte frame, ordered sequence wrap and retired manual op rejection");
    end
  endtask
  always @(posedge l_clk)
    if (SECURE && reservation_enable_src && io.owner_enable && sample_valid_src && epoch_valid_src &&
        io.owner_epoch[15:0] == rx_event_epoch_queue[15:0] &&
        io.before_event_end !== io.mod_le32(
            now32_src, rx_event_end_queue[31:0] - 1'b1
        ))
      $fatal(1, "CCM deadline mismatch now=%h end=%h", now32_src, rx_event_end_queue[31:0]);

  reg switch_started = 0;
  always @(posedge l_clk) begin
    if (rx_switch_accept_queue && !switch_started)
      $fatal(1, "switch accepted before synchronous context load");
    switch_started <= rx_switch_request_queue && !rx_switch_accept_queue;
  end
  task switch_slot(input integer slot_id, conn);
    begin
      wr('h2a0, slot_id);
      poll('h2a4, 'h1ff, 'h100 | (slot_id << 4));
      if (rx_active_slot_queue !== slot_id || rx_lmac_connection_src !== conn)
        $fatal(1, "context identity slot %d conn %h", rx_active_slot_queue, rx_lmac_connection_src);
    end
  endtask
  wire keys_erased;
  if (SECURE) begin
    assign keys_erased = {io.keys.rx_key, io.keys.tx_key, io.keys.rx_iv, io.keys.tx_iv,
                          io.keys.rx_counter, io.keys.tx_counter, io.keys.reference,
                          io.rx_owner.secret_cpu, rx_lmac_security_src, io.protected_context,
                          io.private_installed} === 0;
  end

  task stop_session(input integer stop_mode, input bit radio_timeout = 0, started = 0,
                    quarantine = 0, input integer requested_stop_id = 0, expected_event = -1);
    integer stop_id;
    begin
      stop_id = requested_stop_id == 0 ? 100 + stop_mode : requested_stop_id;
      if (!started) begin
        wr('h210, stop_mode);
        wr('h0b0, stop_id);
      end
      if (radio_timeout) begin
        wait (io.drained);
        wr('h224, 23);
      end
      poll('h0b4, -1, stop_id);
      if (started && !quarantine && !keys_erased) $fatal(1, "STOP ACK retained key");
      expect_word('h214, stop_id);
      rd('h218, value);
      if(value[23:16] !== (radio_timeout ? 8'h5f : 8'h7f) || value[1:0]!==stop_mode ||
      (radio_timeout && (!value[8] || value[7:2]!==23)) ||
      (quarantine && {value[26],value[8:2]} !== {2'b11,6'd24}))
        $fatal(1, "stop summary %h", value);
      rd('h21c, value);
      if (value == 0) $fatal(1, "stop time");
      rd('h220, value);
      if (value[31:16] !== modifying_token[15:0])
        $fatal(1, "stop command id %h expected %h", value, modifying_token[15:0]);
      if (expected_event >= 0 && value[15:0] !== expected_event[15:0])
        $fatal(1, "STOP event id %h expected %h", value[15:0], expected_event[15:0]);
      if (stop_mode == 2 && !radio_timeout && !quarantine && (io.context_valid !== 0 || io.frame_valid !== 0))
        $fatal(1, "clear-session retained configuration");
      wr('h0b8, stop_id);
      if (radio_timeout) begin
        expect_word('h0a0, 0);
        expect_word('h0a4, 0);
      end
      end_binding();
      modifying_token = 0;
      expect_word('h0d8, 0);
    end
  endtask
  task configure_secure;
    begin
      configure_rx(1);
      wr('h128, 5);
      wr('h0c0, 11);
      wr('h0c4, 0);
      wr('h0c8, EPOCH[31:0]);
      wr('h0cc, EPOCH[63:32]);
      wr('h0d0, 1);
    end
  endtask
  // The radio-vector scenarios exercise the committed-key consumer with a known
  // key/nonce. The separate public-pairing scenario drives the real SEC MMIO
  // producer. These forces are limited to the existing RTL commit boundary.
  reg [127:0] vector_key;
  reg [63:0] vector_iv, vector_handle, vector_binding;
  reg [2:0] vector_slot;
  reg [38:0] vector_rx_counter, vector_tx_counter;
  reg vector_direction;
  task put_security(input integer command_id = 2, input logic [38:0] rx_counter = 0, tx_counter = 0,
                    input bit fresh_key = 0, input integer slot_id = 0, conn_tag = 31);
    begin
      bit provision_resident;
      provision_resident = (rx_counter != 0 || tx_counter != 0) && !io.context_valid[slot_id];
      if (provision_resident) switch_slot(6, 0);
      if (!io.context_valid[slot_id]) put_context(slot_id, conn_tag, 1);
      if (io.slot_conn[slot_id] !== conn_tag[15:0]) $fatal(1, "fixture commit binding");
      vector_slot = slot_id;
      vector_handle = command_id;
      vector_binding = {48'd1, conn_tag[15:0]};
      vector_key = 128'h000102030405060708090a0b0c0d0e0f ^
                   (fresh_key ? 128'h80808080808080808080808080808080 : 128'd0);
      vector_iv = FT2_PEER || TIMED_PHY ? 64'h7071727374757677 : fresh_key ? 64'd1 : 64'd0;
      vector_direction = !terminal_role;
      vector_rx_counter = rx_counter;
      vector_tx_counter = tx_counter;
      @(negedge s_axi_aclk);
      force io.sec_commit_slot = vector_slot;
      force io.sec_commit_handle = vector_handle;
      force io.sec_commit_binding = vector_binding;
      force io.sec_commit_key = vector_key;
      force io.sec_commit_iv = vector_iv;
      force io.sec_commit_tx_direction = vector_direction;
      force io.sec_commit_rx_counter = vector_rx_counter;
      force io.sec_commit_tx_counter = vector_tx_counter;
      force io.sec_commit_valid = 1'b1;
      do @(posedge s_axi_aclk); while (!io.sec_commit_ready);
      @(negedge s_axi_aclk);
      release io.sec_commit_valid;
      release io.sec_commit_slot;
      release io.sec_commit_handle;
      release io.sec_commit_binding;
      release io.sec_commit_key;
      release io.sec_commit_iv;
      release io.sec_commit_tx_direction;
      release io.sec_commit_rx_counter;
      release io.sec_commit_tx_counter;
      if (provision_resident) switch_slot(slot_id, conn_tag);
    end
  endtask
  task secure_session;
    begin
      corrupt_tag = $test$plusargs("corrupt_mic");
      configure_secure();
      if (link_rate != 0) begin
        wr('h0d4, 1);
        wr('h0d8, 1);
        expect_word('h0d8, 0);
        if (FT2_PEER) begin
          wr('h0d4, 2);
          wr('h0d8, 1);
          expect_word('h0d8, 0);
        end
        wr('h0d4, link_profile);
        wr('h128, 3);
        wr('h0d8, 1);
        expect_word('h0d8, 0);
      end else begin
        // Access retunes the radio after a primary advertisement. END_SESSION
        // discards its last sealed A1 FRAME even before a SECURITY is installed.
        wr('h128, 3);
        wr('h0d8, 1);
        put_context(0, 31, 0);
        put_frame(0, 0, 0, 'h21);
        end_binding();
        expect_word('h0d8, 0);
        $display("PASS unkeyed END_SESSION with retained access FRAME");
      end
      wr('h128, 5);
      wr('h0d8, 1);
      expect_word('h040, EXT_CAP | 'h60083 | 32'h00100000);
      if (link_rate != 0) expect_word('h09c, link_profile);
      if (TX_PLAIN_BYTES) begin
        put_context(0, 31, 1, 255, 0, 0, 0, 24'h66a275, 32'ha1551234, 0, 0, 0, 1524);
      end else put_context(0, 31, 1);
      put_security();
      if (link_rate == 3) put_frame(0, 0, 0, 'h21, 4, 1);
      if (rx_lmac_security_src[720] !== 1 || rx_lmac_security_src[127:0] !==
          128'h000102030405060708090a0b0c0d0e0f)
        $fatal(1, "secure context install");
      if (TX_PLAIN_BYTES) begin
        put_frame(0, 1, 0, 'h20, 1521, 1);
        if (seal_jobs != 0) $fatal(1, "oversize request reached SEC");
      end
      put_frame(0, 1, 0, 'h21, DAC_CHECK ? LOCAL_PLAIN_BYTES : corrupt_tag ? 3 : 4);
      // AES-CCM-4 oracle for QRST, TX direction 1, initial counter and IV zero, one zero AAD octet.
      if (!DAC_CHECK && (io.payload[0] !== (corrupt_tag ? 32'h557a82ff : 32'h447a82ff) ||
          io.payload[1] !== (corrupt_tag ? 32'h00a17728 : 32'h3adc838e)))
        $fatal(1, "sealed bytes %h %h", io.payload[0], io.payload[1]);
      $display("PASS direct commit, in-place upgrade and CCM TX wire bytes");
      // The independent peer can encode while the second local bank seals.
      if (!TX_PLAIN_BYTES) generate_peer();
      fork
        if (TX_PLAIN_BYTES) generate_peer();
        put_frame(1, 1, !DAC_CHECK, 'h22, DAC_CHECK ? LOCAL_PLAIN_BYTES : 0);
      join
      if ($test$plusargs("resident_deadline")) begin
        switch_slot(1, 0);
        put_security(3, 0, 0, 1, 1, 47);
        put_context(1, 47, 1, 255, 1);
        put_frame(0, 1, 0, 'h21);
        put_frame(1, 1, 0, 'h22);
        switch_slot(0, 31);
      end
      put_event(1, 110, 1);
      event_result(110, 1);
      if (DAC_CHECK && !FT2_PEER) check_dac_frame(255);
      if ((FT2_PEER && $test$plusargs("ft2_retry")) || (DAC_CHECK && link_rate == 3)) begin
        integer sealed;
        sealed = seal_jobs;
        put_event(1, 112, 1, TX_PLAIN_BYTES ? 95 : 77, 0, 1);
        event_result(112, 1, 'h21);
        if (seal_jobs != sealed) $fatal(1, "retransmission sealed a new nonce");
        if (DAC_CHECK && !FT2_PEER) check_dac_frame(255);
      end
      put_event(2, 111, 1, 77, 0, 1);
      ft2_prior_takes = takes;
      play_peer();
      if (corrupt_tag) begin
        poll('h12c, 3, 2);
        get_result(2);
        get_result(3);
        if (receipt[0][31:26] !== 6'b000001 || receipt[0][25:20] !== 13 ||
            receipt[0][19:16] !== 5 || receipt[7][31:28] !== 3 ||
            rx_lmac_counters_src[39:0] !== 0)
          $fatal(1, "invalid MIC accepted or misreported %h %h", receipt[0], receipt[7]);
        if (FT2_PEER && takes != ft2_prior_takes) $fatal(1, "MIC failure emitted DAC samples");
        $display("PASS corrupted CCM tag denied without delivery or RX counter advance");
      end else begin
        event_result(111, 0);
        if (TX_PLAIN_BYTES > 251) begin
          if ($signed(abs_now32_src - last_take) <= 0 || $signed(end_at - abs_now32_src) <= 0)
            $fatal(1, "long reply retired outside the post-DAC drain interval");
          $display("FT2 retired %0d samples after last take, %0d before grant end",
                   abs_now32_src - last_take, end_at - abs_now32_src);
        end
        if (DAC_CHECK && !FT2_PEER) check_dac_frame(510);
        receive_result(111, 1);
        if ($test$plusargs("resident_deadline"))
          $display(
              "FT1 physical peer last=%0d first DAC take=%0d delta=%0d samples",
              peer_last_sample,
              first_take,
              first_take - peer_last_sample
          );
        $display(
            "PASS CCM MIC, %0d plaintext bytes, RX counter and first DAC at +%0d samples (%0dSPS)",
            PEER_PLAIN_BYTES, first_take - peer_last_sample, sps);
      end
      stop_session(2);
      if (!keys_erased || io.state !== io.IDLE) $fatal(1, "clear left key state or busy FSM");
      $display("PASS encrypted session teardown");
    end
  endtask
  // Independent AES-CCM-4 vectors for QRST (one zero AAD octet, TX direction 1).
  localparam [63:0] TX_COUNTER_0 = 64'h3adc838e447a82ff, TX_COUNTER_1 = 64'ha5192ae038821f63;
  task bind_secure;
    configure_secure();
    if (link_rate != 0) wr('h0d4, link_profile);
    wr('h0d8, 1);
    expect_word('h0d8, 1);
  endtask

  task exchange_and_release_frames(input bit authenticated);
    generate_peer(authenticated ? 8 : 4);
    put_frame(0, 1, 0, 'h21);
    put_frame(1, 1, 1, 'h22);
    put_event(1, 120, 1);
    event_result(120, 1, 'h21);
    put_event(2, 121, 1);
    play_peer();
    event_result(121, 0);
    receive_result(121, 1, authenticated);
    ctl(2, 'h21, 0);
    ctl(2, 'h22, 1);
  endtask

  task check_upgrade;
    put_context(0, 31, 1);
    exchange_and_release_frames(0);
    if (rx_lmac_counters_src !== {40'd1, 40'd1} || rx_lmac_current_valid_src !== 0)
      $fatal(1, "plaintext counters before direct upgrade");
    put_security(2, 1, 1);
    if ({io.context_valid[0],io.protected_context[0],rx_lmac_security_src[720]} !== 3'b111 ||
        rx_lmac_security_src[461:384] !== {39'd1,39'd1} ||
        rx_lmac_counters_src !== {40'd1,40'd1})
      $fatal(1, "direct upgrade changed live counters");
    put_frame(0, 1, 0, 'h21);
    if ({io.payload[1], io.payload[0]} !== TX_COUNTER_1) $fatal(1, "upgraded TX nonce");
  endtask
  task check_first_install;
    wr('h3000, '1, 2);
    desc[0] = 'h32534c53;
    submit(4, 4);
    if (!keys_erased) $fatal(1, "obsolete staging installed a key");
    put_context(0, 31, 1);
    put_security();
    if ({io.owner_ready, rx_lmac_security_src[720]} !== 2'b11) $fatal(1, "direct commit");
  endtask

  integer reload_bytes = 0;
  reg check_reload = 0;
  reg [63:0] reload_expected = TX_COUNTER_0;
  always @(posedge l_clk) if (sec_tx_job_src && sec_tx_job_ready_src) seal_jobs++;
  always @(posedge s_axi_aclk)
    if (check_reload && io.loading_event && io.transmitter.byte_valid && io.byte_ready) begin
      if (io.load_bank !== 0 || io.byte_index !== reload_bytes || reload_bytes >= 8 ||
          io.transmitter.byte_data !== reload_expected[8*reload_bytes+:8])
        $fatal(1, "EVENT reload byte %d data %h", reload_bytes, io.transmitter.byte_data);
      reload_bytes++;
    end

  task check_retransmission;
    integer before_takes;
    put_security();
    put_context(0, 31, 1, 255, 1);
    put_frame(0, 1, 0, 'h21);
    for (int event_num = 0; event_num < 2; event_num++) begin
      reload_bytes = 0;
      before_takes = takes;
      check_reload = 1;
      put_event(1, 122 + event_num, 0, 77 + event_num);
      event_result(122 + event_num, 1, 'h21);
      check_reload = 0;
      if (reload_bytes != 8 || takes - before_takes != 312 + 8*32 + 96 ||
          io.bank_seed[0] !== 77 + event_num || rx_lmac_counters_src !== {40'd1,40'd0} ||
          seal_jobs != 1)
        $fatal(
            1,
            "retry %d reload=%d samples=%d counters=%h jobs=%d",
            event_num,
            reload_bytes,
            takes - before_takes,
            rx_lmac_counters_src,
            seal_jobs
        );
    end
    $display("PASS two EVENT seeds replay eight BRAM ciphertext/MIC bytes, one seal, TX=1");
  endtask

  task check_empty;
    integer before_takes;
    put_security(2, 3, 7);
    put_context(0, 31, 1, 255, 1);
    put_frame(0, 1, 1, 'h21);
    if ({io.bank_secure[0], io.bank_wire_len[0]} !== 0) $fatal(1, "empty TX gained MIC");
    generate_peer(0);
    before_takes = takes;
    put_event(2, 124, 0);
    play_peer();
    event_result(124, 0);
    get_result(3);
    if (receipt[0] !== (32'h64000000 | 124) || receipt[6][30:20] !== 0 ||
        receipt[6][19:0] !== 4 || receipt[7][31:28] !== 0 || receipt[7][23:16] !== 2 ||
        takes - before_takes != (link_rate == 3 ? 1248 : 312) || rx_lmac_counters_src !== {40'd7,40'd3} || seal_jobs != 0)
      $fatal(
          1,
          "empty A2 RX %h %h %h TX samples=%d counters=%h",
          receipt[0],
          receipt[6],
          receipt[7],
          takes - before_takes,
          rx_lmac_counters_src
      );
    if (link_rate == 3 && (access_sync !== receipt[1] ||
        24'(access_last - access_sync) !== 24'd1008 || first_take != peer_last_sample + 2000))
      $fatal(
          1,
          "1M empty A2 timing: sync=%0d last=%0d IFS=%0d",
          access_sync,
          access_last,
          first_take - peer_last_sample
      );
    $display(
        "PASS protected empty A2 TX/RX, zero wire and receipt lengths, no MIC or counter advance");
  endtask

  task check_lookahead;
    put_security();
    put_context(0, 31, 1, 256, 1);
    put_frame(0, 1, 0, 'h21, 252, 1);
    put_context(0, 31, 1, 254, 1);
    put_frame(0, 1, 0, 'h21, 251, 1);
    if ({io.frame_valid, rx_lmac_counters_src} !== 0 || seal_jobs != 0)
      $fatal(1, "oversize FRAME reached CCM");
    put_context(0, 31, 1, 255, 1);
    put_frame(0, 1, 0, 'h21);
    put_frame(1, 1, 0, 'h22);
    if (io.frame_valid !== 3 || io.bank_secure !== 3 || io.bank_wire_len[0] !== 8 ||
        io.bank_wire_len[1] !== 8 || {io.payload[1],io.payload[0]} !== TX_COUNTER_0 ||
        {io.payload[513],io.payload[512]} !== TX_COUNTER_1 ||
        rx_lmac_counters_src !== {40'd2,40'd0})
      $fatal(1, "two sealed frame banks");
    // Probe the public 64-bit interface while both 16-bit FRAMEs are live.
    @(negedge l_clk);
    force sec_tx_read_index_src = 0;
    force sec_tx_id_src = 64'h22;
    #1;
    if ({sec_tx_cached_src, sec_tx_cache_slot_src, sec_tx_read_ready_src} !== 3'b111)
      $fatal(1, "lookahead FRAME did not match bank 1");
    force sec_tx_job_src = 1;
    force sec_tx_read_src = 1;
    force sec_tx_id_src = 64'h8000_0000_0000_0022;
    #1;
    if ({sec_tx_job_reject_src, sec_tx_job_ready_src, sec_tx_cached_src,
         sec_tx_cache_slot_src, sec_tx_read_ready_src} !== 5'b10000)
      $fatal(1, "out-of-range FRAME aliased bank 1");
    force sec_tx_id_src = 64'h0000_0000_0001_0021;
    #1;
    if ({sec_tx_job_reject_src, sec_tx_job_ready_src, sec_tx_cached_src,
         sec_tx_cache_slot_src, sec_tx_read_ready_src} !== 5'b10000)
      $fatal(1, "out-of-range FRAME aliased bank 0");
    release sec_tx_job_src;
    release sec_tx_read_src;
    release sec_tx_read_index_src;
    release sec_tx_id_src;
    generate_peer();
    put_event(1, 125, 1);
    event_result(125, 1, 'h21);
    put_event(2, 126, 1);
    play_peer();
    event_result(126, 0, 'h22);
    receive_result(126, 1);
    $display("PASS FRAME limits 252 and 251+4>254, both CCM vectors, ACK selects bank 1");
  endtask

  integer axi_edges = 0, source_edges = 0;
  always @(posedge s_axi_aclk) axi_edges++;
  always @(posedge l_clk) source_edges++;
  integer accepted_axi, accepted_src;
  always @(posedge s_axi_aclk)
    if (io.schedule_write && io.resident_mode) begin
      accepted_axi = axi_edges;
      accepted_src = source_edges;
    end else if (io.schedule_complete && io.resident_mode)
      $display(
          "switch %0d to %0d elapsed AXI=%0d source=%0d",
          io.active_slot,
          io.target,
          axi_edges - accepted_axi,
          source_edges - accepted_src
      );
  task private_frame(input integer slot_id, gen, expected = 0);
    desc[0] = 'h32464c53;
    desc[1] = (slot_id << 8) | 2;
    desc[2] = 'h40021;
    desc[3] = 4 << 9;
    desc[4] = gen;
    desc[5] = 'h54535251;
    submit(6, expected);
  endtask
  wire [63:0] slot_b_wire;
  wire [31:0] key_probe;
  wire [38:0] selected_counter;
  wire [7:0] wire_probe, history_probe;
  reg [(LONG_TX ? 14 : 11):0] scrub_probe;
  if (SECURE) begin
    assign slot_b_wire = {io.payload[1025], io.payload[1024]};
    assign key_probe = io.keys.direct.lifecycle.records[scrub_probe[4:0]];
    assign selected_counter = rx.i_phy_queue.retained.lmac.owner.tx.current_counter_r;
    assign wire_probe = rx.i_phy_queue.retained.lmac.secure.crypto.tx.cache.mem[scrub_probe];
    assign history_probe = rx.i_phy_queue.retained.lmac.owner.rx.wire_ram[scrub_probe[11:0]];
  end
  task check_resident(input bit inject_bad_mic, input bit inactive_erase = 0);
    integer before_takes;
    put_security();
    put_context(0, 31, 1, 255, 1);
    private_frame(0, 7);
    if ({io.payload[1], io.payload[0]} !== TX_COUNTER_0) $fatal(1, "slot A CCM");
    put_event(1, 122, 0);
    event_result(122, 1, 'h21);
    switch_slot(1, 0);
    put_context(0, 31, 1, 255, 0, 1, 2);
    put_context(1, 31, 1, 255, 0, 0, 2);
    put_security(3, 0, 39'h100000007, 1, 1, 47);
    put_context(1, 47, 1, 255, 1);
    private_frame(0, 9, 1);
    private_frame(1, 9);
    if (slot_b_wire !== 64'h15dbee3814a012d2) $fatal(1, "slot B CCM %h", slot_b_wire);
    private_frame(1, 7, 2);
    if (rx_lmac_counters_src !== {40'h100000008,40'd0} || selected_counter!==39'h100000007 || seal_jobs!=2)
      $fatal(1, "slot B counter or stale generation");
    put_frame(1, 1, 1, 'h22);
    put_event(1, 123, 1);
    event_result(123, 1, 'h21);
    peer_ccm_short = 64'hb5a045ae5025dc17;
    if (inject_bad_mic) begin
      corrupt_tag = 1;
      generate_peer(8);
      put_event(2, 124, 1);
      before_takes = takes;
      play_peer();
      poll('h12c, 3, 2);
      get_result(2);
      get_result(3);
      if (receipt[7][31:28]!==3 || rx_lmac_counters_src!=={40'h100000008,40'd0} ||
        takes!=before_takes)
        $fatal(1, "slot B MIC rejection");
    end
    switch_slot(0, 31);
    if(rx_lmac_counters_src!=={40'd1,40'd0} || io.bank_generation[0]!==7 ||
       io.physical_slot[0]!==1 || rx_lmac_current_sn_src!==0 || rx_lmac_expected_nesn_src!==0)
      $fatal(1, "slot A restore");
    check_reload = 1;
    reload_bytes = 0;
    put_event(1, 125, 0);
    event_result(125, 1, 'h21);
    check_reload = 0;
    if (reload_bytes != 8 || seal_jobs != 2) $fatal(1, "A retried with new seal");
    corrupt_tag = 0;
    peer_ccm_short = PEER_CCM_WIRE;
    generate_peer(8);
    put_frame(1, 1, 1, 'h22);
    put_event(2, 126, 1);
    play_peer();
    event_result(126, 0);
    receive_result(126, 1);
    if (inject_bad_mic) begin
      $display("PASS slot B MIC quarantine preserves slot A authenticated RX and exact retry");
      return;
    end
    if (inactive_erase) switch_slot(1, 47);
    ctl(1, 'h10, 0);
    if(io.context_valid!==2 || (inactive_erase ? !io.private_installed :
       (io.private_installed || io.frame_valid || rx_lmac_security_src)))
      $fatal(1, "A erase affected wrong binding");
    for (integer i = 0; i < 32; i++) begin
      scrub_probe = i;
      #1;
      if (key_probe !== (i == 22 ? 32'd31 : i == 24 ? 2 : 0))
        $fatal(1, "slot A lifecycle word %0d", i);
    end
    for (integer i = 0; i < 512; i++) begin
      scrub_probe = i;
      #1;
      if ({wire_probe, history_probe} !== 0) $fatal(1, "slot A retained wire at %0d", i);
    end
    if (LONG_TX) begin
      for (integer j = 512; j < 4096; j++) begin
        scrub_probe = j;
        #1;
        if (wire_probe !== 0) $fatal(1, "long ciphertext residue %0d", j);
      end
    end
    for (integer i = 0; i < 1024; i++) if (io.payload[i] !== 0) $fatal(1, "mirror residue %d", i);
    if (inactive_erase) switch_slot(0, 0);
    put_context(1, 31, 1, 255, 0, 0, 2);
    switch_slot(1, 47);
    if (rx_lmac_counters_src !== {40'h100000008, 40'd0} || slot_b_wire !== 64'h15dbee3814a012d2)
      $fatal(1, "B restore");
    reload_expected = 64'h15dbee3814a012d2;
    reload_bytes = 0;
    check_reload = 1;
    put_event(1, 127, 1, 78);
    event_result(127, 1, 'h21);
    check_reload = 0;
    if (reload_bytes != 8) $fatal(1, "slot B retry byte count");
    if (seal_jobs != 2) $fatal(1, "B retry resealed");
    peer_ccm_short = 64'hb5a045ae5025dc17;
    generate_peer(8);
    put_event(2, 128, 1);
    play_peer();
    event_result(128, 0);
    receive_result(128, 1, 1, 1);
    $display("PASS interleaved independent CCM A/B, generation, retry, isolated erase");
  endtask
  task check_switch_stop(input bit after_apply);
    put_security();
    put_context(0, 31, 1, 255, 1);
    wr('h210, 2);
    fork
      wr('h2a0, 1);
      begin
        if (after_apply) @(posedge rx_switch_accept_queue);
        else wait (io.select_keys);
        wr('h0b0, 102);
      end
    join
    wait (io.stop_busy && !io.schedule_pending);
    if (io.active_slot !== (after_apply ? 3'd1 : 3'd0) ||
        io.active_slot !== rx_active_slot_queue || io.active_slot !== io.key_slot ||
        io.schedule_rejected !== !after_apply)
      $fatal(1, "STOP/cut inconsistent active identity");
    stop_session(2, 0, 1);
    $display("PASS STOP with switch after_apply=%0d", after_apply);
  endtask
  task check_migration;
    put_context(0, 31, 1);
    put_context(7, 47, 1);
    ctl(1, 'h10, 0);
    switch_slot(7, 47);
    put_security(2, 0, 0, 1, 7, 47);
    put_context(7, 47, 1, 255, 1, 1);
    private_frame(7, 9);
    if (rx_lmac_counters_src !== {40'd1, 40'd0} || !rx_lmac_security_src[720] || io.quarantined)
      $fatal(1, "slot seven preconfigured plaintext upgrade");
    $display("PASS preconfigured slot seven upgrade");
  endtask
  task check_switch_fence;
    put_security();
    put_context(0, 31, 1, 255, 1);
    private_frame(0, 19);
    wr('h2a0, 1);
    end_binding(3);
    poll('h2a4, 'h1ff, 'h110);
    switch_slot(0, 31);
    if(io.frame_valid!==1 || io.bank_generation[0]!==19 || rx_lmac_counters_src!=={40'd1,40'd0})
      $fatal(1, "refused end-session mutated the outgoing frame");
    $display("PASS rejected END_SESSION during switch retains old slot");
  endtask
  task check_revoke;
    integer release_token;
    // Binding scope remains locked and obsolete key commands are refused.
    for (int i = 0; i < 5; i++) wr('h0c0 + 4 * i, 32'hfeedface);
    wr('h3000, '1, 2);
    desc[0] = 'h32534c53;
    submit(4, 4);
    if (!keys_erased) $fatal(1, "obsolete private install reached CCM");
    put_security();
    put_context(0, 31, 1, 255, 1);
    exchange_and_release_frames(1);
    if (rx_lmac_counters_src !== {40'd1, 40'd1}) $fatal(1, "old connection counters");
    release_token = token + 1;
    fork
      begin
        wait (io.command_ack == release_token);
        if (!keys_erased || io.context_valid !== 0 || io.code !== 0)
          $fatal(1, "key still live at RELEASE ACK");
      end
      ctl(1, 'h10, 0);
    join
    wr('h3000, '1, 2);
    if (!keys_erased) $fatal(1, "consumed connection reinstalled");
    put_security(4, 7, 9, 1, 0, 32);
    put_context(0, 32, 1, 255, 1);
    put_frame(0, 1, 0, 'h21);
    if ({io.payload[1],io.payload[0]} !== 64'h218b452a2dadbebd ||
        rx_lmac_counters_src !== {40'd10,40'd7})
      $fatal(1, "fresh connection key/IV/counter");
    $display(
        "PASS wrong-slot SECURITY denied, RELEASE erases keys at ACK, old binding denied, fresh CCM vector");
  endtask

  task check_abort(input bit during_seal);
    put_security();
    put_context(0, 31, 1, 255, 1);
    wr('h210, 2);
    start_frame(0, 1, 0, 'h21, 32);
    wait (io.byte_index == 3 && io.state == (during_seal ? io.SEAL_SEND : io.CIPHER_CAPTURE));
    fork
      begin
        if (during_seal) wr('h0e0, 1);
        else wr('h0b0, 102);
      end
      begin
        do @(posedge s_axi_aclk); while (!io.word_write);
        if (io.byte_index != 3 || io.state !== (during_seal ? io.SEAL_SEND : io.CIPHER_CAPTURE))
          $fatal(1, "abort write missed byte 3, state=%d byte=%d", io.state, io.byte_index);
        wait (io.command_ack == token);
        if (io.code !== 6 || io.state !== io.IDLE) $fatal(1, "aborted FRAME ACK");
      end
    join
    finish_command(6);
    if (io.frame_valid !== 0) $fatal(1, "aborted bank became usable");
    if (during_seal) begin
      get_result(4);
      if (receipt[0][27:16] !== {2'd2, 6'd24, 4'd4}) $fatal(1, "seal fault");
    end
    stop_session(2, 0, !during_seal, during_seal);
    if (!keys_erased || io.state !== io.IDLE) $fatal(1, "STOP/CLEAR retained key or busy FSM");
    if (during_seal) $display("PASS SEAL_SEND quarantine returns 6, STOP/CLEAR erases keys");
    else $display("PASS CIPHER_CAPTURE STOP returns 6, drains and erases keys");
  endtask

  // One FT1 A2 burst per rate, through the board's ADC pins and AXI mailbox.
  // The last partial word must contain zero padding, as required by READ2.
  always @(posedge l_clk) begin
    if (fast_play && pair_tick) fast_index <= fast_index + 1;
    if (rx_fast_exclusive_cpu && (dac_take || dac_active || io.bound))
      $fatal(1, "exclusive RX drove DAC or acquired BIND");
  end
  task check_fast_rx;
    integer samples, length;
    string filename;
    reg [8:0] prbs;
    reg [31:0] expected;
    // The deployed FCLK stays at 83.333 MHz in both RF clock profiles.
    for (integer rate = 1; rate <= 2; rate++) begin
      fast_clock = 1;
      filename   = $sformatf("iq_%0dm.mem", 1 << rate);
      if (rate == 1) begin
        if (!$value$plusargs("samples2=%d", samples)) $fatal(1, "missing 2M sample count");
        length = 37;
      end else begin
        if (!$value$plusargs("samples4=%d", samples)) $fatal(1, "missing 4M sample count");
        length = 255;
      end
      if (samples < 1 || samples > $size(fast_iq)) $fatal(1, "IQ size %d", samples);
      $readmemh(filename, fast_iq, 0, samples - 1);
      select = 1;
      wr('h01c, 1);
      wr('h014, EPOCH[31:0] - 3 + rate);
      wr('h018, EPOCH[63:32]);
      rx_command(1);
      poll(8, 'h18, 'h18);
      wr('h078, 0);
      // Passive FT1: ACTIVE=0, mode[28:26]=1/2, CRC24, CONNECT, LID=0.
      // The old factory bit is illegal, even when active FT2 is available.
      wr('h07c, (rate << 26) | 'h11000000, 2);
      wr('h07c, (rate << 26) | 'h01000000);
      expect_word('h07c, (rate << 26) | 'h01000000);
      wr('h080, 'h555555);
      rx_command(6);
      rd('h020, value);
      if (value[23:20] !== rate || !rx_fast_exclusive_cpu)
        $fatal(1, "failed passive mode readback %h", value);
      select = 0;
      wr('h128, 5);
      wr('h0d8, 1);
      expect_word('h0d8, 0);
      select = 1;
      rx_command(7);
      expect_word('h104, 0);
      wait (rx.phy_ready_src);
      @(negedge l_clk);
      fast_index = 0;
      fast_play  = 1;
      wait (fast_index == samples);
      @(negedge l_clk);
      fast_play = 0;
      rx_command(7);
      expect_word('h100, 'h10003);
      expect_word('h104, 'h27);
      expect_word('h128, length);
      expect_word('h12c, length << 9);
      prbs = 'h1ff;
      for (integer off = 0; off < length; off += 4) begin
        expected = 0;
        for (integer bitpos = 0; bitpos < 32 && off + bitpos / 8 < length; bitpos++) begin
          expected[bitpos] = prbs[0];
          prbs = {prbs[0] ^ prbs[4], prbs[8:1]};
        end
        expect_word('h160 + off, expected);
      end
      rx_command(7);
      expect_word('h104, 0);
      rx_command(2);
      rx_command(3);
      rd('h020, value);
      if ((value & 'hf00083) != 0 || rx_fast_exclusive_cpu)
        $fatal(1, "passive RX did not drain %h", value);
      $display("PASS FT1 %0d Msym/s AXI snapshot all %0d bytes, CRC, STOP", 1 << rate, length);
    end
    fast_clock = 0;
    bind_secure();
    select = 1;
    wr('h07c, 'h11000000, 2);
    wr('h07c, 'h05000000);
    wr('h010, ((rx_token + 1) << 8) | 6, 2);
    wr('h07c, 'h09000000);
    wr('h010, ((rx_token + 1) << 8) | 6, 2);
    rd('h020, value);
    if (value[22:20] != 0 || !io.bound || rx_fast_exclusive_cpu)
      $fatal(1, "bound 1M session lost RX ownership");
    $display("PASS bound 1M rejects passive high-rate request");
  endtask
  always @(posedge l_clk) begin
    if (link_rate == 3 && rx.phy_input_valid_src && rx.phy_input_consume_src) begin
      access_sync <= rx.phy_input_sample_src;
      access_last <= rx.phy_input_last_low;
    end
  end
  always @(posedge l_clk) begin
    if (link_rate == 3 && !rx_ft2_link_src && dac_take) begin
      if (dac_index[1:0] == 0) first_iq = {dac_i, dac_q};
      else if ({dac_i, dac_q} !== first_iq) $fatal(1, "DAC changed within a repeated 1M sample");
    end
  end
  task check_access16;
    integer count_before;
    reg [31:0] tail_hi;
    configure_rx(0);
    select = 1;
    rd('h020, value);
    if (value[23:20] !== 3 || rx_fast_exclusive_cpu) $fatal(1, "retained access mode %h", value);
    select = 0;
    expect_word('h2ac, MASK_TAIL);
    wr('h128, 5);
    wr('h0d4, 3);
    wr('h0d8, 1);
    expect_word('h0d8, 0);
    wr('h0d4, 1);
    wr('h128, 3);
    wr('h0d8, 1);
    expect_word('h0d8, 1);
    put_context(0, 11, 0);
    put_frame(0, 0, 0, 'h21);
    count_before = takes;
    loopback = 1;
    put_event(1, 101, 0);
    event_result(101, 1);
    loopback = 0;
    if (takes - count_before != 2144 || last_take - first_take != 2143)
      $fatal(1, "A1 length/continuity %0d %0d", takes - count_before, last_take - first_take);
    tail_hi = last_take + 4 * (MASK_TAIL + 8);
    if (io.reply_executor.reply_hi32 !== tail_hi)
      $fatal(1, "A1 physical self mask %h expected %h", io.reply_executor.reply_hi32, tail_hi);
    receive_result(101, 0, 0);
    // Last bit of four payload bytes and CRC is 119 physical symbols past the
    // decoded first sync bit. Both published tags must be raw ADC ordinals.
    if (receipt[1] !== access_sync || 24'(access_last - access_sync) !== 24'd1904)
      $fatal(1, "A1 sync/last metadata %h %h", access_sync, access_last);
    end_binding();
    modifying_token = 0;
    expect_word('h0d8, 0);
    select = 1;
    rx_command(2);
    rx_command(3);
    select = 0;
    $display("PASS 1M access at 16 MS/s: 2144 physical takes, A1 CRC/bytes, raw tags, tail N=%0d",
             MASK_TAIL);
  endtask

  // Copy the physical A1 TX once, then replay it outside the self-mask in RX_ONLY.
  reg record_access = 0;
  reg access_take;
  always @(posedge l_clk) access_take <= record_access && dac_take;
  always @(negedge l_clk)
    if (access_take) begin
      peer_wave[peer_count] <= {physical_i, physical_q};
      peer_count <= peer_count + 1;
    end
  integer reconfig_pulses = 0;
  always @(posedge l_clk)
    if (RECONFIG && rx.phy_cfg_src && rx.cmd_command_src == 13) begin
      reconfig_pulses++;
      if (!rx.phy_configure_src || rx.phy_cancel_src || rx.i_phy_queue.cancel)
        $fatal(1, "PHY_RECONFIG did not reload the parser with the queue live");
    end
  always @(posedge s_axi_aclk)
    if (RECONFIG && rx.busy_cpu && rx.mb_command_cpu == 13 && !rx.owner_epoch_valid_cpu)
      $fatal(1, "PHY_RECONFIG revoked the owner epoch during the mailbox command");

  task wait_reconfig_permit;
    for (int i = 0; i < 4096; i++) begin
      @(negedge s_axi_aclk);
      if (rx_reconfig_permit_cpu) return;
    end
    $fatal(1, "PHY reconfigure permit: cmd=%0d mailbox=%0d event=%0b schedule=%0b quiet=%b/%b",
           token, rx_token, io.event_live, io.schedule_pending, io.tx_quiet, io.quiet_sync);
  endtask

  task listen_result(input integer tag, prior_takes);
    poll('h12c, 3, 2);
    get_result(2);
    if (receipt[0] !== ('h60000000 | tag) || receipt[3] != 0 || takes != prior_takes)
      $fatal(1, "RX_ONLY transmitted or failed %h", receipt[0]);
  endtask

  task reconfigure_phy(input logic [31:0] link, crc, profile, input logic [1:0] rate,
                       input bit ft2);
    logic [63:0] initial_base, initial_now;
    integer previous_pulses;
    initial_base = base_src;
    initial_now = now_src;
    previous_pulses = reconfig_pulses;
    wait_reconfig_permit();
    select = 1;
    wr('h07c, link);
    wr('h080, crc);
    rx_command(13);
    select = 0;
    wr('h0d4, profile);
    expect_word('h09c, profile);
    wait (rx_phy_ready_src && io.bound_rate_src == rate && io.ft2_format_sync[1] == ft2);
    if (!io.bound || io.mode != 5 || !rx.owner_epoch_valid_cpu || epoch_src != EPOCH ||
        base_src != initial_base || now_src <= initial_now || !rx.phy_enabled_src ||
        rx_ft2_link_cpu != ft2 || rx_link_rate_cpu != rate || rx_ft1_a2_16_cpu != (profile == 3) ||
        (ft2 && rx_ft2_lid_cpu != link[23:0]) || io.physical_valid != 0 ||
        reconfig_pulses != previous_pulses + 1)
      $fatal(1, "reconfigure lost retained session or PHY %h", link);
  endtask

  logic [63:0] instant_apply, instant_start;
  logic [63:0] instant_id;
  int instant_gen = 0;
  int instant_changes = 0;
  always @(posedge l_clk) begin
    if (TIMED_PHY && rx_timed_change_src) begin
      instant_changes++;
      if (now_src !== instant_apply || reservation_enable_src || dac_active || dac_take)
        $fatal(1, "instant applied at %0d, expected %0d with idle RX/TX", now_src, instant_apply);
      $display("PHY instant source commit sample=%0d target=%h", now_src, rx_timed_target_src);
    end
    if (TIMED_PHY && io.instant_block_src && dac_take)
      $fatal(1, "DAC take while the PHY instant fence was closed");
    if (TIMED_PHY && rx.timed_cfg_src && rx.i_phy_queue.cancel)
      $fatal(1, "parser change canceled the security queue");
  end

  task read_instant(input int status, profile, input bit applied = 0);
    poll('h2c4, -1, status);
    expect_word('h2ec, instant_gen);
    expect_word('h2f0, instant_id[31:0]);
    expect_word('h2f4, instant_id[63:32]);
    expect_word('h2f8, applied ? instant_apply[31:0] : 0);
    expect_word('h2fc, applied ? instant_apply[63:32] : 0);
    expect_word('h300, instant_start[31:0]);
    expect_word('h304, instant_start[63:32]);
    expect_word('h308, profile);
    expect_word('h09c, profile);
  endtask

  task arm_instant(input int profile, delay_samples, input int status = 1, active_profile = 3,
                   input int start_offset = 12000);
    instant_gen++;
    instant_id = 64'habcdef0000000000 | 64'(instant_gen);
    instant_apply = now_src + 64'(delay_samples);
    instant_start = instant_apply + 64'(start_offset);
    wr('h2cc, profile);
    wr('h2d0, instant_gen);
    wr('h2d4, instant_id[31:0]);
    wr('h2d8, instant_id[63:32]);
    wr('h2dc, instant_apply[31:0]);
    wr('h2e0, instant_apply[63:32]);
    wr('h2e4, instant_start[31:0]);
    wr('h2e8, instant_start[63:32]);
    wr('h2c8, 1);
    read_instant(status, active_profile);
  endtask

  task play_protected_duplicate(input int tag, input bit ack);
    int before_takes;
    timed_peer_sequence = ack ? 9'h010 : 9'h000;
    peer_count = 0;
    peer_index = 0;
    generate_peer();
    before_takes = takes;
    put_event(3, tag, 0);
    play_peer();
    wait (io.publish_event);
    if (rx.i_phy_queue.observation_duplicate !== 1 ||
        io.final_ack_cpu !== ack || (ack && io.final_ack_tag_cpu != 'h21))
      $fatal(
          1,
          "duplicate or ACK lost across PHY: obs=%b ACK=%b/%h",
          rx.i_phy_queue.observation_duplicate,
          io.final_ack_cpu,
          io.final_ack_tag_cpu
      );
    listen_result(tag, before_takes);
    get_result(3);
    if (receipt[0] !== ((ack ? 32'he4e00000 : 32'h64e00000) | tag) ||
        receipt[5][31:16] !== (ack ? 16'h21 : 16'd0) || receipt[7][31:28] !== 4'h2)
      $fatal(
          1,
          "duplicate receipt carried a frame or lacked verified MIC/ACK: %h %h %h",
          receipt[0],
          receipt[5],
          receipt[7]
      );
    if (dma_receipt[12] !== 1 || dma_receipt[13] !== 1) $fatal(1, "duplicate counters");
    expect_word('h0a4, 0);
    if (rx_lmac_current_valid_src !== !ack || rx_lmac_counters_src !== {40'd1, 40'd1})
      $fatal(1, "duplicate advanced a counter or lost the TX candidate");
  endtask

  task check_timed_phy;
    logic [63:0] initial_base, original_wire;
    logic [720:0] installed_security;
    logic [3:0] link_bits;
    int before_takes;
    bind_secure();
    expect_word('h040, EXT_CAP | 'he0083 | 32'h00100000);
    expect_word('h2c0, 'h00010000);
    put_security();
    initial_base = base_src;
    installed_security = rx_lmac_security_src;

    arm_instant(2, 6000, 3);
    arm_instant(ft2_profile, 6000, 3, 3, 255);
    arm_instant(ft2_profile | 'h10000, 6000, 3);
    wr('h058, 'h40);
    expect_irq_pending('h40);  // Rejected ARM publishes a receipt.
    wr('h07c, 'h40);
    expect_irq_pending(0);
    arm_instant(ft2_profile, 6000);
    expect_irq_pending('h40);  // Accepted ARM publishes its pending receipt.
    wr('h2d4, instant_id[31:0] + 1);
    wr('h2c8, 2);
    read_instant(1, 3);
    expect_irq_pending(0);  // A command write clears the previous receipt IRQ.
    wr('h2d4, instant_id[31:0]);
    wr('h2c8, 2);
    read_instant(5, 3);
    expect_irq_pending('h40);
    wr('h07c, 'h40);
    expect_irq_pending(0);
    wait (now_src > instant_apply);
    if (instant_changes != 0) $fatal(1, "canceled PHY changed");
    instant_id[63:32] ^= 1;
    wr('h2d8, instant_id[63:32]);
    wr('h2c8, 1);
    read_instant(3, 3);  // A different ID cannot reuse the canceled generation.

    if ($test$plusargs("instant_negative")) begin
      put_context(1, 47, 1);
      arm_instant(ft2_profile, 6000, 3);
      // The rejection didn't affect the second connection's scheduling.
      switch_slot(1, 47);
      put_frame(0, 1, 0, 'h21);
      put_event(4, 140, 0);
      event_result(140, 1, 'h21);
      stop_session(2, 0, 0, 0, 110);
      // Recovery starts a new binding in the original fixed-rate mode.
      wr('h0c0, 12);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      put_security();
      put_frame(0, 1, 0, 'h21);
      before_takes = takes;
      // An old DAC job accepted before ARM still owns a physical reference.
      // Its target is after the PHY instant, so it must never take a sample.
      put_event(4, 141, 0);
      wait (io.execution == io.EV_RUN);
      arm_instant(ft2_profile, 128);
      read_instant(4, 3);
      if (instant_changes != 0 || takes != before_takes)
        $fatal(1, "busy instant changed PHY or emitted samples");
      put_event(3, 142, 0, 77, 6);
      wr('h2a0, 0);
      poll('h2a4, 3, 2);
      poll('h12c, 3, 2);
      get_result(2);
      if (receipt[0][15:0] !== 141 || receipt[3] != 0 || takes != before_takes)
        $fatal(1, "expired old reservation was not retired without emission");
      switch_slot(1, 0);
      put_context(1, 47, 1);
      put_frame(0, 1, 0, 'h21);
      put_event(4, 143, 0);
      event_result(143, 1, 'h21);
      before_takes = takes;
      wr('h2a0, 0);
      poll('h2a4, 3, 2);
      stop_session(2, 0, 0, 0, 111);
      wr('h0c0, 13);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      put_security();
      // Late ARM is expired by the absolute source clock even with healthy queues.
      arm_instant(ft2_profile, -100, 4);
      stop_session(2, 0, 0, 0, 112);
      wr('h0c0, 14);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      put_security();
      arm_instant(ft2_profile, 20000);
      stop_session(2, 0, 0, 0, 113);
      poll('h2c4, -1, 5);
      wait (now_src > instant_apply);
      if (instant_changes != 0 || takes != before_takes || !keys_erased)
        $fatal(1, "STOP did not cancel the instant and erase the bound context");
      wr('h0c0, 15);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      put_security();
      // Loss of the readiness witness cannot be masked by a successful TX commit.
      force io.rx_timed_ready_src = 1'b0;
      arm_instant(ft2_profile, 8000);
      read_instant(4, 0);
      release io.rx_timed_ready_src;
      if (instant_changes != 1 || takes != before_takes || !rx_ft2_link_src)
        $fatal(1, "partial PHY change did not stay fenced");
      put_event(3, 144, 0, 77, 6);
      wr('h2a0, 1);
      poll('h2a4, 3, 2);
      stop_session(2, 0, 0, 0, 115);
      $display(
          "PASS multi-slot ARM rejection, late/busy/partial expiry, link fence, STOP cancel and rebind");
      return;
    end

    arm_instant(ft2_profile, 64000);
    put_frame(0, 1, 0, 'h21);
    original_wire = {io.payload[1], io.payload[0]};
    put_event(4, 131, 0);
    event_result(131, 1, 'h21);
    check_dac_frame(PEER_PLAIN_BYTES + 4, PEER_PLAIN_BYTES + 4);
    generate_peer();
    before_takes = takes;
    put_event(3, 132, 0);
    play_peer();
    listen_result(132, before_takes);
    receive_result(132, 1, 1, 0, 0, 40'd1, 0);
    link_bits = rx_lmac_state_src[3:0];
    if (rx_lmac_counters_src !== {40'd1, 40'd1} || !rx_lmac_current_valid_src)
      $fatal(1, "old encrypted event did not finish while armed");
    planned_origin = instant_apply[31:0] - 240;
    put_event(4, 133, 0, 77, 1);
    planned_origin = 0;
    read_instant(2, ft2_profile, 1);
    if (instant_changes != 1 || io.physical_valid != 0 || !rx_ft2_link_src ||
        rx_link_rate_src != 2 || rx_ft2_pilot4_src !== pilot4 ||
        io.active_slot != 0 || rx_lmac_connection_src != 31 || epoch_src != EPOCH ||
        base_src != initial_base || rx_lmac_security_src !== installed_security ||
        rx_lmac_counters_src !== {40'd1, 40'd1} || rx_lmac_state_src[3:0] !== link_bits ||
        {io.payload[1], io.payload[0]} !== original_wire)
      $fatal(1, "upshift changed the context, security or candidate");
    planned_origin = instant_start[31:0];
    put_event(4, 134, 0);
    planned_origin = 0;
    event_result(134, 1, 'h21);
    play_protected_duplicate(135, 0);

    arm_instant(3, 8000, 1, ft2_profile);
    read_instant(2, 3, 1);
    if (instant_changes != 2 || io.physical_valid != 0 || rx_ft2_link_src ||
        !rx_ft1_a2_16_cpu || rx_link_rate_src != 3 || rx_lmac_security_src !== installed_security ||
        rx_lmac_counters_src !== {40'd1, 40'd1} || {io.payload[1], io.payload[0]} !== original_wire)
      $fatal(1, "downshift changed the context, security or candidate");
    planned_origin = instant_start[31:0];
    put_event(4, 136, 0);
    planned_origin = 0;
    event_result(136, 1, 'h21);
    check_dac_frame(PEER_PLAIN_BYTES + 4, PEER_PLAIN_BYTES + 4);
    play_protected_duplicate(137, 1);
    ctl(2, 'h21, 0);
    if (seal_jobs != 1) $fatal(1, "reframing sealed a second nonce");
    stop_session(2, 0, 0, 0, 114);
    $display(
        "PASS FT1 / FT2 4M / FT1 protected DAC retry, RX duplicate and original candidate ACK");
  endtask

  task check_phy_reconfigure;
    integer before_takes;
    logic [79:0] slot0_counters;
    logic [720:0] slot0_security;
    configure_secure();
    select = 1;
    poll(8, 'h1000, 'h1000);
    wr('h010, ((rx_token + 1) << 8) | 13, 2);
    select = 0;
    wr('h0d4, 2);
    wr('h0d8, 1);
    expect_word('h0d8, 1);
    put_security();
    put_context(0, 31, 1, 255, 1);
    put_frame(0, 1, 0, 'h21);
    put_event(1, 110, 0);
    event_result(110, 1, 'h21);
    slot0_counters = rx_lmac_counters_src;
    slot0_security = rx_lmac_security_src;
    if (slot0_counters !== {40'd1, 40'd0} || seal_jobs != 1)
      $fatal(1, "slot 0 did not transmit with the first TX counter");

    // A passive 2M mailbox word must fail without changing the active PHY.
    wait_reconfig_permit();
    select = 1;
    wr('h07c, 'h0566a275);
    rx_command(13, 1);
    select = 0;
    if (rx_link_rate_cpu != 1 || !rx.owner_epoch_valid_cpu)
      $fatal(1, "passive reconfigure changed retained ownership");

    reconfigure_phy('h0cffffff, 'h00555555, 1, 3, 0);
    if (rx_lmac_counters_src !== slot0_counters || rx_lmac_security_src !== slot0_security)
      $fatal(1, "ACCESS_16M changed slot 0 security");
    link_rate = 3;
    switch_slot(2, 0);
    put_context(2, 63, 0);
    put_frame(0, 0, 0, 'h21);
    before_takes  = takes;
    record_access = 1;
    put_event(4, 111, 0);
    event_result(111, 1, 'h21);
    record_access = 0;
    if (takes - before_takes != 2144 || peer_count != 2144 || seal_jobs != 1)
      $fatal(1, "retained A1 did not transmit 2144 plaintext samples");
    ctl(2, 'h21, 0);
    wait (abs_now32_src > last_take + 4 * (MASK_TAIL + 8));
    put_event(3, 112, 0);
    play_peer();
    listen_result(112, before_takes + 2144);
    receive_result(112, 0, 0);
    $display("PASS retained A1 TX_ONLY and RX_ONLY on the same epoch");

    reconfigure_phy(ft2_link_word | 'h01000000 | 24'h66a275, 'h00551234, ft2_profile, 1, 1);
    link_rate = 1;
    switch_slot(1, 0);
    put_security(3, 0, 0, 1, 1, 47);
    put_context(1, 47, 1, 255, 1, 0, 0, ALT_LID, ALT_CRC);
    put_frame(0, 1, 0, 'h21);
    put_event(4, 113, 0, 77, 1);  // Slot 1 cannot run against slot 0's FT2 LID.
    reconfigure_phy(ft2_link_word | 'h01000000 | ALT_LID, ALT_CRC, ft2_profile, 1, 1);
    put_event(4, 114, 0);
    event_result(114, 1, 'h21);
    // Independent AES-CCM-4, slot 1's key, RX IV and counter zero.
    peer_ccm_short = 64'hb5a045ae5025dc17;
    generate_peer();
    put_frame(1, 1, 1, 'h22);
    put_event(2, 115, 1);
    play_peer();
    event_result(115, 0);
    receive_result(115, 1);
    if (rx_lmac_security_src[127:0] !== 128'h808182838485868788898a8b8c8d8e8f)
      $fatal(1, "slot 1 did not retain its own key");

    switch_slot(0, 31);
    if (rx_lmac_counters_src !== slot0_counters || rx_lmac_security_src !== slot0_security)
      $fatal(1, "slot 0 counters or key changed on restore");
    if ($test$plusargs("a2_reconfig")) begin
      reconfigure_phy('h2d66a275, 'ha1551234, 3, 3, 0);
      link_rate = 3;
    end else reconfigure_phy('h2566a275, 'ha1551234, 2, 1, 0);
    if (rx_ft2_lid_cpu != 0 || rx.ft2_committed_rate_cpu != 0)
      $fatal(1, "stale FT2 identity after FT1 restore");
    put_event(4, 116, 0);
    event_result(116, 1, 'h21);
    if (rx_lmac_counters_src !== slot0_counters || seal_jobs != 2)
      $fatal(1, "restored FT1 retry consumed a new counter");
    peer_ccm_short = PEER_CCM_WIRE;
    if (link_rate == 3) begin
      peer_count = 0;
      peer_index = 0;
    end
    generate_peer();
    before_takes = takes;
    put_event(3, 117, 0);
    play_peer();
    listen_result(117, before_takes);
    receive_result(117, 1, 1, 0, 0);
    stop_session(2);
    $display(
        "PASS retained FT1 2M / A1 ACCESS_16M / FT2 2M / FT1 profile %0d with counters and MIC",
        link_profile);
  endtask

  task sec_write_bytes(input [13:0] address, input integer length, input [551:0] data);
    reg [31:0] word_value;
    for (int i = 0; i < length; i += 4) begin
      word_value = 0;
      for (int j = 0; j < 4 && i + j < length; j++) word_value[8*j+:8] = data[8*(length-1-i-j)+:8];
      wr(address + 14'(i), word_value);
    end
  endtask

  integer sec_tag = 0;
  task sec_command(input int slot, input [63:0] handle, input int op, length, command);
    wr('h410, slot);
    wr('h414, handle[31:0]);
    wr('h418, handle[63:32]);
    wr('h41c, op);
    wr('h420, ++sec_tag);
    wr('h430, length);
    wr('h408, command);
    if (command == 'h10 || command == 'h11) begin
      for (int i = 0; i < 2048; i++) begin
        repeat (1024) @(posedge s_axi_aclk);
        rd('h40c, value);
        if (value[1]) break;
      end
    end
    poll('h40c, 'hff03, 2);
    expect_word('h424, sec_tag);
  endtask

  task hold_plain_security_start;
    desc[0] = 'h32464c53;
    desc[1] = 2;
    desc[2] = 'h30021;
    desc[3] = (3 << 9) | 3;
    desc[4] = 6;
    submit(5);
    put_event(1, 117, 0);
    event_result(117, 1, 'h21);
  endtask

  task receive_first_protected(input logic [63:0] first_protected_rx,
                               input logic [39:0] rx_counter_after = 40'd1,
                               input logic [7:0] tx_counter_high = 0);
    reg [79:0] counters;
    if (io.frame_valid !== 1 || io.bank_secure[0] || io.payload[0] !== 6)
      $fatal(1, "early security commit changed the retained plaintext start");
    counters = rx_lmac_counters_src;
    put_event(1, 119, 0);
    event_result(119, 1, 'h21);
    if (io.bank_wire_len[0] !== 3 || rx_lmac_counters_src !== counters)
      $fatal(1, "plaintext start retransmission changed wire length or counters");
    put_frame(1, 1, 1, 'h22);
    peer_ccm_short = first_protected_rx;
    generate_peer(8);
    put_event(2, 118, 1);
    play_peer();
    event_result(118, 0, 'h22);
    receive_result(118, 1, 1, tx_counter_high, 1, rx_counter_after);
    ctl(2, 'h21, 0);
    ctl(2, 'h22, 1);
    $display("PASS first protected RX authenticates while acknowledging retained plaintext start");
  endtask

  task check_security_subsystem;
    integer fd;
    reg [351:0] pairing_context;
    reg [551:0] peer_check;
    reg [223:0] sk_params;
    reg [127:0] sk;
    reg [63:0] iv, wire_expected, first_protected_rx, handles[2];
    reg [511:0] publics[2];
    reg [31:0] lo, hi;
    fd = $fopen("transport_sec.txt", "r");
    if ($fscanf(
            fd,
            "%h %h %h %h %h %h %h %h %h",
            publics[0],
            publics[1],
            pairing_context,
            peer_check,
            sk_params,
            sk,
            iv,
            wire_expected,
            first_protected_rx
        ) != 9)
      $fatal(1, "invalid Transport pairing fixture");
    $fclose(fd);
    expect_word('h040, EXT_CAP | 'h60083 | 32'h00100000);
    expect_word('h400, 'h10000);
    expect_word('h404, 'h35);
    poll('h40c, 5, 4);
    bind_secure();
    wr('h3000, '1, 2);
    wr('h500, '1, 2);
    sec_entropy_error = 0;
    sec_entropy_valid = 1;
    for (int slot = 0; slot < 2; slot++) begin
      if (slot == 0) begin
        put_context(0, 31, 1, 255, 0, 0, 0, 24'h66a275, 32'ha1551234, 1, 39'h100000006,
                    39'h200000005);
        if (rx_lmac_counters_src !== {40'h200000005, 40'h100000006})
          $fatal(1, "restarted cleartext owner discarded the previous counters");
        put_context(0, 31, 1, 255, 0, 0, 1, 24'h66a275, 32'ha1551234, 1, 39'd1, 39'd1);
      end else put_context(slot, 31 + 16 * slot, 1, 255, 0, 0, 0, 24'h66a275, 32'ha1551234, 1);
      sec_command(slot, 0, 0, 0, 'h10);
      rd('h428, lo);
      rd('h42c, hi);
      handles[slot] = {hi, lo};
      if (handles[slot] == 0 || (slot && handles[slot] == handles[0]))
        $fatal(1, "KEYGEN returned a stale handle");
      expect_word('h434, 64);
      for (int i = 0; i < 16; i++) begin
        rd('h4c0 + 14'(4 * i), lo);
        if ({lo[7:0], lo[15:8], lo[23:16], lo[31:24]} !== publics[slot][511-32*i-:32])
          $fatal(1, "KEYGEN public key mismatch");
      end
    end
    for (int slot = 0; slot < 2; slot++) begin
      sec_write_bytes('h440, 64, publics[1-slot]);
      sec_command(slot, handles[slot], 0, 64, 'h11);
      sec_write_bytes('h440, 44, pairing_context);
      sec_command(slot, handles[slot], 0, 44, 4);
      sec_write_bytes('h440, 69, peer_check);
      sec_command(slot, handles[slot], 1, 69, 3);
      if (slot == 0) hold_plain_security_start();
      sec_write_bytes('h440, 28, sk_params);
      sec_command(slot, handles[slot], 0, 28, 5);
      expect_word('h434, 0);
      for (int i = 0; i < 64; i += 4) expect_word('h4c0 + 14'(i), 0);
    end
    if (rx_lmac_security_src[720] !== 1 ||
        {rx_lmac_security_src[319:256], rx_lmac_security_src[127:0]} !== {iv, sk})
      $fatal(1, "active commit did not install the derived SK/IV");
    receive_first_protected(first_protected_rx, 40'h100000007, 8'h02);
    put_frame(0, 1, 0, 'h21);
    if ({io.payload[1], io.payload[0]} !== wire_expected)
      $fatal(1, "shared AES8 CCM did not use the derived session key");
    put_event(1, 120, 0);
    event_result(120, 1, 'h21);
    switch_slot(1, 47);
    if (rx_lmac_security_src[720] !== 1 ||
        {rx_lmac_security_src[319:256], rx_lmac_security_src[127:0]} !== {iv, sk})
      $fatal(1, "resident commit did not restore the derived SK/IV");
    sec_command(0, handles[0], 0, 0, 6);
    if (rx_lmac_security_src[720] !== 1 || rx_lmac_security_src[127:0] !== sk)
      $fatal(1, "inactive revoke affected a different resident key");
    // Cut during publication, before the DMA has seen either result.
    // The pending RX observation must retire before the vault can finish.
    put_frame(0, 1, 1, 'h21);
    generate_peer(0);
    put_event(2, 121, 0);
    play_peer();
    wr('h210, 2);
    dma_hold_b = 1;
    wait (io.needs_retire != 0);
    wr('h0b0, 12);
    wait (dma_memory.b_pending);
    if (io.stop_available || io.stop_dma_drained || io.sec_stop_done)
      $fatal(1, "STOP passed a blocked result write");
    dma_hold_b = 0;
    poll('h0b4, '1, 12);
    if (io.ring_count != 0 || io.needs_retire != 0 || rx_observation_valid_src != 0)
      $fatal(1, "STOP retained a result or observation");
    expect_word('h40c, 4);
    if (!keys_erased) $fatal(1, "STOP acknowledged before key and RX owner erase");
    get_result(2);
    get_result(3);
    if (receipt[0][15:0] !== 121) $fatal(1, "STOP lost RX tag");
    wr('h0b8, 12);
    end_binding();
    if (io.event_tag !== 0 || io.sec_revoke_valid)
      $fatal(1, "END_SESSION did not finish the global revoke");
    $display("PASS SEC MMIO, active and resident direct commits, shared AES8 CCM, revoke and STOP");
  endtask

  task check_entropy_ingress;
    expect_word('h404, 'h35);
    poll('h40c, 5, 4);
    bind_secure();
    wr('h3000, '1, 2);
    put_context(0, 31, 1, 255, 0, 0, 0, 24'h66a275, 32'ha1551234, 1);
    sec_entropy_error = 0;
    wr('h420, 1);
    wr('h408, 'h10);
    repeat (512) begin
      if (sec_entropy_ready) break;
      @(negedge s_axi_aclk);
    end
    if (!sec_entropy_ready) begin
      rd('h40c, value);
      $fatal(1, "KEYGEN did not request a seed, status=%h", value);
    end
    sec_entropy_valid = 1;
    @(negedge s_axi_aclk);
    if (sec_entropy_ready !== 0) $fatal(1, "DRBG did not accept external seed");
    sec_entropy_valid = 0;
    sec_entropy_error = 1;
    poll('h40c, 'hff03, 'h702);
    expect_word('h428, 0);
    expect_word('h42c, 0);
    expect_word('h434, 0);
    $display("PASS Transport P-256 external entropy handshake and fail-closed KEYGEN");
  endtask

  task check_transport_irq;
    reg [63:0] start_at, ready_at;
    expect_word(
        'h040,
        EXT_CAP | 32'h00120003 | (SECURE ? 32'h00040080 : 0) | (TIMED_FASTLOCK ? 32'h100 : 0));
    expect_word('h058, 0);
    expect_word('h078, 0);
    expect_irq_pending(0);

    wr('h058, 'hffffff08);
    expect_word('h058, 'h08);
    // An unbound END_SESSION must be rejected and acknowledged.
    fork
      wr('h088, 1);
      begin
        wait (io.aw_valid && io.aw == 'h088);
        wait (io.w_valid);
        wait (io.state == io.COMMAND_COMPLETE);
        #1;
        if (io.irq_complete[3] !== 1'b1) $fatal(1, "END completion missing");
      end
    join
    expect_word('h06c, 1);
    expect_word('h070, 2);
    expect_irq_pending('h08);
    fork
      wr('h088, 2);
      begin
        wait (io.irq_new_command[3]);
        @(posedge s_axi_aclk);
        #1;
        if (io.irq_raw[3] !== 0) $fatal(1, "END retained prior completion");
      end
    join
    expect_word('h06c, 2);
    expect_word('h070, 2);
    expect_word('h07c, 'h08);
    wr('h07c, 'h08);
    expect_irq_pending(0);

    configure_rx(0);
    @(negedge l_clk);
    source_clock_run = 0;
    wr('h080, 1);
    wr('h058, 'h10);
    wr('h07c, 'h10);
    if (!io.busy_port) $fatal(1, "time request did not hold the transport port busy");
    expect_word('h058, 'h10);
    expect_irq_pending(0);
    source_clock_run = 1;
    wait (io.state == io.TIME_COPY && io.word_index == 7);
    fork
      wr('h07c, 'h10);
      wait (io.irq_clear_write && io.irq_complete[4]);
    join
    poll('h084, -1, 1);
    expect_irq_pending('h10);
    wr('h07c, 'h10);
    expect_irq_pending(0);

    if (SECURE) begin
      wr('h058, 'h20);
      wr('h420, 1);
      wr('h408, 0);  // Unsupported opcode still produces a real SEC completion.
      poll('h40c, 3, 2);
      expect_word('h424, 1);
      expect_irq_pending('h20);
      wr('h420, 2);
      fork
        wr('h408, 0);
        begin
          wait (io.irq_new_command[5]);
          @(posedge s_axi_aclk);
          #1;
          if (io.irq_raw[5] !== 1'b0) $fatal(1, "new SEC command retained completion");
        end
      join
      poll('h40c, 3, 2);
      expect_word('h424, 2);
      expect_irq_pending('h20);
      wr('h07c, 'h20);
      expect_irq_pending(0);
    end
    begin
      wr('h128, 3);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      if (TIMED_FASTLOCK) begin
        wr('h058, 'h80);
        start_at = now_src + 1000;
        ready_at = start_at + 16000;
        wr('h34c, 1);
        wr('h350, start_at[31:0]);
        wr('h354, start_at[63:32]);
        wr('h358, ready_at[31:0]);
        wr('h35c, ready_at[63:32]);
        wr('h360, 1);
        wr('h348, 1);
        poll('h374, 'h20, 'h20);
        expect_irq_pending('h80);
        wr('h07c, 'h80);
        expect_irq_pending(0);
        wr('h348, 3);  // ACK drops ready while the reservation returns to idle.
        poll('h344, 7, 0);
        expect_irq_pending('h80);
        wr('h07c, 'h80);
        expect_irq_pending(0);
      end else begin
        put_context(0, 11, 0);
        put_frame(0, 0, 0, 'h21);
        put_event(4, 100, 0);
        poll('h12c, 3, 2);
        poll('h078, 1, 1);
        poll('h00c, 8, 8);
        expect_irq_pending(0);
        wr('h058, 1);
        expect_irq_pending(1);
        wr('h07c, 'hff);
        expect_word('h078, 1);
        expect_irq_pending(1);
        wr('h058, 0);
        expect_irq_pending(0);
        wr('h058, 1);
        expect_irq_pending(1);
        event_result(100, 1);
        poll('h078, 1, 0);
        expect_irq_pending(0);
      end
    end
    $display("PASS Transport IRQ mask, pending, W1C, busy writes and enabled sources");
  endtask

  reg [8*16-1:0] ccm_case;
  task dma_submit(input integer op, words, n);
    integer off, txslot;
    begin
      off = (dma_sq_tail & 63) * 16;
      txslot = dma_sq_tail & 15;
      dma_memory.mem[off] = token;
      dma_memory.mem[off+1] = op | (txslot << 8) | ((n != 0) << 12) | (n << 16);
      dma_memory.mem[off+2] = words * 4;
      dma_memory.mem[off+3] = 0;
      for (int i = 0; i < 12; i++) dma_memory.mem[off+4+i] = i < words ? desc[i] : 0;
      for (int i = 0; i < (n + 3) / 4; i++) dma_memory.mem[2048+txslot*512+i] = desc[words+i];
      dma_sq_tail = (dma_sq_tail + 1) & 127;
      wr('h610, dma_sq_tail);
    end
  endtask

  task dma_get_cq(input integer kind);
    integer off;
    begin
      for (int i = 0; i < 100000; i++) begin
        rd('h618, value);
        if (value != dma_cq_tail) break;
      end
      if (value == dma_cq_tail) $fatal(1, "DMA CQ timeout kind=%d", kind);
      off = 1024 + (dma_cq_tail & 63) * 16;
      for (int i = 0; i < 16; i++) dma_receipt[i] = dma_memory.mem[off+i];
      if (dma_receipt[0] !== kind || dma_receipt[15] !== (32'h32435100 | (dma_cq_tail >> 6)))
        $fatal(
            1,
            "DMA CQ kind=%h expected=%d phase=%h tail=%d",
            dma_receipt[0],
            kind,
            dma_receipt[15],
            dma_cq_tail
        );
      dma_cq_tail = (dma_cq_tail + 1) & 127;
      wr('h61c, dma_cq_tail);
    end
  endtask

  task dma_reset_rings;
    begin
      wr('h604, 0);
      poll('h608, 4, 4);
      wr('h604, 2);
      dma_sq_tail = 0;
      dma_cq_tail = 0;
      dma_rx_tail = 0;
      expect_word('h610, 0);
      expect_word('h614, 0);
      expect_word('h618, 0);
      expect_word('h61c, 0);
      expect_word('h620, 0);
      expect_word('h624, 0);
      expect_word('h62c, 0);
      expect_word('h608, 4);
    end
  endtask

  task dma_time;
    begin
      token++;
      dma_submit(2, 0, 0);
    end
  endtask

  reg [15:0] previous_event_tag;
  reg end_waiting;
  always @(posedge s_axi_aclk) begin
    previous_event_tag <= io.event_tag;
    end_waiting <= s_axi_aresetn && io.end_session && io.state == io.CLEAR_WAIT;
    if (s_axi_aresetn && end_waiting && !io.end_session && !io.sec_stop_done)
      $fatal(1, "END_SESSION completed before the global STOP acknowledgement");
    if (s_axi_aresetn && io.state == io.EVENT_PREP && io.event_tag !== previous_event_tag)
      $fatal(1, "unaccepted EVENT changed the active tag");
  end

  if (TIMED_PHY) begin : check_instant_fences
    wire waiting = io.timed_phy.reservation.phase_src == io.timed_phy.reservation.SRC_WAIT;
    wire settling = io.timed_phy.reservation.phase_src == io.timed_phy.reservation.SRC_READY;
    wire failed = io.timed_phy.reservation.failed_src;
    always @(posedge l_clk)
      if (sample_valid_src && epoch_valid_src) begin
        if (io.instant_fence_src !== (settling || (waiting && now_src >= instant_apply - 32)))
          $fatal(1, "PHY fence did not align with the guard sample");
        if (io.instant_block_src !== ((settling || failed || (waiting && now_src == instant_apply)) &&
                                     io.timed_phy.reservation.slot_matches_src))
          $fatal(
              1,
              "PHY block mismatch now=%d apply=%d block=%b wait=%b settle=%b failed=%b slot=%d accepted=%b",
              now_src,
              instant_apply,
              io.instant_block_src,
              waiting,
              settling,
              failed,
              rx_active_slot_queue,
              io.switch_accepted
          );
      end
  end

  // STOP must inhibit new work on the write edge. From the next edge on,
  // the outstanding-work predicate must agree with the full DMA status.
  always @(posedge s_axi_aclk)
    if (s_axi_aresetn) begin
      if (io.w_valid && io.wd_nonzero !== (|io.wd)) $fatal(1, "W predecode mismatch");
      if (io.word_write && io.aw == 'h0b0 && io.bound && !io.stop_busy && !io.stop_available &&
          io.wd != 0 && io.stop_inhibit !== 1'b1)
        $fatal(1, "STOP admitted work on the write edge");
      if (io.stop_busy && io.stop_dma_drained !== io.dma_quiet)
        $fatal(1, "STOP drain differs from DMA status");
      if (io.instant_stop !== (io.stop_inhibit || io.session_destroy))
        $fatal(1, "PHY cancellation edge changed");
      if (io.dma_port_owned !== (io.dma_enable || !io.dma_quiet))
        $fatal(1, "DMA ownership changed");
      for (int i = 0; i < 8; i++)
      if (io.context_valid[i] && io.slot_broadcast[i] !== (&io.slot_lid[i]))
        $fatal(1, "slot LID predecode mismatch");
    end

  // Capture the words seen on the stream independently of the DMA CQ packer.
  reg [31:0] streamed_header[0:9];
  always @(posedge s_axi_aclk)
    if (io.state == io.TIME_COPY || io.state == io.SLOT_HEADER)
      streamed_header[io.word_index] <= io.response_word;
  task check_dma;
    integer burst_count, rx_before, cq_before, off, n, txlen, ring_off;
    begin
      expect_word('h600, 'h10000);
      rd('h040, value);
      if (!value[1]) $fatal(1, "missing DMA capability");
      wr('h604, 1, 2);
      wr('h60c, DMA_BASE + 1, 2);
      wr('h60c, DMA_BASE);
      wr('h610, 128, 2);
      wr('h61c, 128, 2);
      wr('h620, 32, 2);
      dma_reset_rings();
      if (secure_case) begin
        bind_secure();
        put_context(0, 31, 1);
        put_security();
        txlen = 251;
      end else begin
        configure_rx(1);
        wr('h128, 3);
        wr('h0d8, 1);
        txlen = 2047;
      end
      dma_begin();
      wr('h604, 2, 2);
      wr('h60c, DMA_BASE, 2);
      wr('h1000, 0, 2);
      wr('h068, 1, 2);
      wr('h058, 5);
      if (!secure_case) put_context(0, 71, 1, 2047);
      // Verify IRQ threshold, timeout and level deassertion independently.
      wr('h628, 2);
      dma_time();
      poll('h618, 127, 1 + dma_cq_tail);
      expect_irq_pending(0);
      dma_time();
      poll('h618, 127, 2 + dma_cq_tail);
      expect_irq_pending(1);
      // The consumer can advance across both ready completions.
      for (int i = 0; i < 2; i++) begin
        off = 1024 + ((dma_cq_tail + i) & 63) * 16;
        if (dma_memory.mem[off] !== 5 || dma_memory.mem[off+2] !== 0 ||
            dma_memory.mem[off+3] !== 0 || dma_memory.mem[off+4] !== 'h32544c53 ||
            dma_memory.mem[off+14] !== 0 || dma_memory.mem[off+15] !== 'h32435100)
          $fatal(1, "DMA TIME CQ layout");
      end
      dma_cq_tail += 2;
      wr('h61c, dma_cq_tail);
      expect_irq_pending(0);
      wr('h628, 'h00000208);
      dma_time();
      poll('h618, 127, dma_cq_tail + 1);
      poll('h05c, 1, 1);
      dma_get_cq(5);
      if (dma_receipt[1] !== token || dma_receipt[2] !== 0 || dma_receipt[3] !== 0 ||
          dma_receipt[14] !== 0)
        $fatal(1, "DMA TIME metadata");
      for (int i = 0; i < 10; i++)
      if (dma_receipt[4+i] !== streamed_header[i]) $fatal(1, "DMA TIME word %d", i);
      expect_irq_pending(0);
      wr('h628, 1);
      burst_count = dma_memory.read_bursts;
      desc[0] = 'h32464c53;
      desc[1] = 2;
      desc[2] = (txlen << 16) | 'h21;
      desc[3] = txlen << 9;
      for (int i = 0; i < (txlen + 3) / 4; i++)
      desc[4+i] = txlen == 2047 ? payload_word(i) : 'h54535251 + i;
      submit(4 + (txlen + 3) / 4);
      if (dma_memory.read_bursts - burst_count != 1 + (txlen + 127) / 128)
        $fatal(1, "TX burst count %d", dma_memory.read_bursts - burst_count);
      if (secure_case) begin
        generate_peer();
        dma_memory.mem[10241] = 'h76543210;
        put_frame(1, 1, 1, 'h22);
        put_event(1, 110, 1);
        dma_get_cq(2);
        put_event(2, 111, 1);
        play_peer();
      end else begin
        target_time = abs_now32_src + 3500;
        end_at = target_time + 67500;
        desc[0] = 'h32454c53;
        desc[1] = (90 << 16) | (1 << 10) | 8;
        desc[2] = 77 | (77 << 16);
        desc[3] = 'h21;
        desc[4] = target_time + 30;
        desc[5] = end_at - 1;
        desc[6] = target_time;
        desc[7] = target_time - 100;
        desc[8] = end_at;
        desc[9] = preamble_samples << 16;
        loopback = 1;
        submit(10);
        wait (abs_now32_src == end_at);
        loopback = 0;
      end
      dma_get_cq(2);
      n = secure_case ? PEER_PLAIN_BYTES : 2047;
      dma_hold_cq_b = 1;
      dma_hold_b = 1;
      wait (dma_memory.b_pending && dma_memory.rx_write);
      rx_before = dma_memory.rx_commits;
      cq_before = dma_memory.cq_commits;
      ring_off  = io.oldest * 8;
      repeat (50) @(posedge s_axi_aclk);
      if (io.slot_released != 0 || dma_memory.cq_commits != cq_before ||
          dma_memory.rx_commits != rx_before)
        $fatal(1, "RX freed or CQ completed before payload B");
      dma_hold_b = 0;
      if (n > 128) begin
        wait (dma_memory.rx_commits == rx_before + (n+127)/128 - 1 &&
              dma_memory.b_pending && dma_memory.rx_write);
        dma_hold_b = 1;
        repeat (50) @(posedge s_axi_aclk);
        if (io.slot_released != 0 || dma_memory.cq_commits != cq_before)
          $fatal(1, "RX freed or CQ completed before final payload B");
        dma_hold_b = 0;
      end
      wait (dma_memory.b_pending && !dma_memory.rx_write);
      if (dma_memory.rx_commits != rx_before + (n + 127) / 128 || io.slot_released != 1)
        $fatal(1, "RX slot release did not follow all payload writes");
      expect_word('h0a4, 1);
      expect_word('h618, dma_cq_tail);
      expect_word('h624, 0);
      expect_irq_pending(0);
      dma_hold_cq_b = 0;
      dma_get_cq(3);
      if (!dma_receipt[2][31] || dma_receipt[2][27:24] !== 0 ||
          dma_receipt[2][10:0] !== n || dma_receipt[2][11] !== 1 ||
          dma_receipt[3][19:0] !== dma_receipt[10][19:0])
        $fatal(1, "RX CQ header %h %h", dma_receipt[2], dma_receipt[3]);
      if (dma_receipt[2] !== {1'b1,3'd0,4'd0,10'd0,streamed_header[1][13:0]} ||
          dma_receipt[3] !== streamed_header[3])
        $fatal(1, "DMA RX slot header ABI");
      for (int i = 0; i < 8; i++)
      if (dma_receipt[4+i] !== io.result_ring[ring_off+i]) $fatal(1, "RX result word %d", i);
      if ({dma_receipt[12],dma_receipt[13],dma_receipt[14]} !==
          {io.result_ring[512+ring_off+0],io.result_ring[512+ring_off+1],io.result_ring[512+ring_off+2]})
        $fatal(1, "RX completion counters differ from fetched counters");
      if (!secure_case && {dma_receipt[12], dma_receipt[13], dma_receipt[14]} !== 96'd0)
        $fatal(1, "plaintext RX receipt exposed counters");
      if (secure_case && (dma_receipt[12] !== io.result_ring[512+ring_off+0] ||
          dma_receipt[13] !== io.result_ring[512+ring_off+1] || dma_receipt[14] !== io.result_ring[512+ring_off+2] ||
          dma_receipt[12] !== 1 || dma_receipt[14][31] !== 1))
        $fatal(1, "RX counters %h %h %h", dma_receipt[12], dma_receipt[13], dma_receipt[14]);
      for (int i = 0; i < n; i++) begin
        if (secure_case) begin
          if (dma_memory.mem[10240+i/4][(i%4)*8+:8] !== 8'(8'h51 + i))
            $fatal(1, "secure RX payload byte %d", i);
        end else if (dma_memory.mem[10240+i/4] !== payload_word(i / 4))
          $fatal(1, "maximum RX payload word %d", i / 4);
      end
      if (secure_case && dma_memory.mem[10241] !== 'h76543210)
        $fatal(1, "RX payload write exceeded aligned length");
      expect_word('h624, 1);
      if (secure_case) wr('h620, 1);
      expect_word('h0a0, 0);
      expect_word('h0a4, 0);
      expect_word('h1bc, 1);
      $display("PASS DMA descriptor, TX/RX burst, receipt and slot retirement");

      if (!secure_case) begin
        ctl(2, 'h21, 0);
        put_frame(0, 1, 0, 'h21);
        // Retain all 16 RX slots on the PS side, then publish a 17th
        // receive event. Its hardware receipt must wait for free space.
        for (int i = 1; i <= 16; i++) begin
          loopback = 1;
          put_event(1, 200 + i, 0);
          dma_get_cq(2);
          loopback = 0;
          if (i == 16) begin
            poll('h608, 32, 32);
            poll('h0a4, -1, 1);
            rx_before = dma_memory.rx_commits;
            repeat (100) @(posedge s_axi_aclk);
            if (dma_memory.rx_commits != rx_before || dma_memory.mem[10240] !== payload_word(0))
              $fatal(1, "RX pool overwrite while full");
            expect_word('h624, 16);
            wr('h620, 1);
          end
          dma_get_cq(3);
          if (dma_receipt[2] !== {1'b1,3'd0,4'(i),10'd0,streamed_header[1][13:0]} ||
              dma_memory.mem[10240+(i&15)*512] !== 'h54535251)
            $fatal(1, "RX pool slot/data %d", i);
        end
        expect_word('h624, 17);
        wr('h620, 17);
        expect_word('h0a4, 0);
        $display("PASS DMA RX pool full, no overwrite and recovery");

        loopback = 1;
        put_event(1, 217, 0);
        dma_get_cq(2);
        loopback = 0;
        dma_hold_cq_b = 1;
        wait (dma_memory.b_pending && !dma_memory.rx_write);
        rx_before = dma_memory.rx_commits;
        dma_fail_write = 1;
        dma_hold_cq_b = 0;
        poll('h608, 8, 8);
        expect_word('h618, dma_cq_tail);
        expect_word('h624, 17);
        expect_word('h0a4, 1);
        dma_fail_write = 0;
        dma_reset_rings();
        wr('h604, 1);
        dma_get_cq(3);
        if ({dma_receipt[2], dma_receipt[3]} !== 64'd0 ||
            dma_receipt[4][28] !== 1'b1 || dma_memory.rx_commits != rx_before)
          $fatal(1, "DMA reset tried to copy an already released RX slot");
        expect_word('h624, 0);
        expect_word('h0a4, 0);
        $display("PASS DMA recovery after RX completion write error");
      end

      // Fill CQ without advancing its consumer. Verify 64 entries remain
      // intact and a further SQ stays pending until space is returned.
      for (int i = 0; i < 64; i++) dma_time();
      poll('h608, 16, 16);
      expect_word('h614, dma_sq_tail);
      dma_time();
      repeat (500) @(posedge s_axi_aclk);
      expect_word('h614, (dma_sq_tail - 1) & 127);
      off = 1024 + (dma_cq_tail & 63) * 16;
      if (dma_memory.mem[off+15] !== ('h32435100 | (dma_cq_tail >> 6)))
        $fatal(1, "CQ overwritten while full");
      for (int i = 0; i < 64; i++) begin
        off = 1024 + ((dma_cq_tail + i) & 63) * 16;
        if (dma_memory.mem[off+1] !== token-64+i ||
            dma_memory.mem[off+15] !== ('h32435100 | (((dma_cq_tail+i)&127)>>6)))
          $fatal(1, "CQ entries did not preserve sequence and phase");
      end
      dma_cq_tail = (dma_cq_tail + 64) & 127;
      wr('h61c, dma_cq_tail);
      dma_get_cq(5);
      $display("PASS DMA CQ full, wrap phase and consumer recovery");

      // An unsubmitted descriptor can be changed while the disabled DMA is quiet.
      off = (dma_sq_tail & 63) * 16;
      dma_time();
      wait (dma_memory.ractive);
      wr('h604, 0);
      poll('h608, 4, 4);
      expect_word('h614, (dma_sq_tail - 1) & 127);
      wr('h080, 775);
      poll('h084, -1, 775);
      expect_word('h180, 'h32544c53);
      token++;
      dma_memory.mem[off] = token;
      wr('h604, 1);
      dma_get_cq(5);
      if (dma_receipt[1] !== token) $fatal(1, "DMA reused a descriptor fetched before disable");

      // STOP must remain pending while the write response is withheld.
      dma_hold_b = 1;
      dma_time();
      wait (dma_memory.b_pending);
      wr('h210, 1);
      wr('h0b0, 776);
      repeat (50) @(posedge s_axi_aclk);
      expect_word('h0b4, 0);
      rd('h608, value);
      if (!value[12] || value[2]) $fatal(1, "STOP failed to wait for B");
      wr('h604, 0);
      wr('h604, 2, 2);
      dma_hold_b = 0;
      poll('h0b4, -1, 776);
      poll('h608, 'hff04, 4);
      dma_get_cq(5);
      wr('h0b8, 776);
      end_binding();
      expect_word('h0d8, 0);
      dma_reset_rings();
      wr('h128, secure_case ? 5 : 3);
      wr('h0d8, 1);
      expect_word('h0d8, 1);
      wr('h604, 1);

      // Force a STOP during a live AXI read burst, then turn DMA off.
      dma_time();
      wait (dma_memory.ractive);
      wr('h210, 2);
      wr('h0b0, 777);
      poll('h0b4, -1, 777);
      poll('h608, 'hff04, 4);
      wr('h604, 0);
      wr('h0b8, 777);
      end_binding();
      expect_word('h0d8, 0);
      dma_reset_rings();
      wr('h604, 1);
      dma_fail_read = 1;
      dma_time();
      poll('h608, 8, 8);
      poll('h05c, 4, 4);
      expect_word('h614, 0);
      dma_fail_read = 0;
      dma_reset_rings();
      wr('h604, 1);
      dma_fail_write = 1;
      dma_time();
      poll('h608, 8, 8);
      poll('h05c, 4, 4);
      expect_word('h618, 0);
      dma_fail_write = 0;
      dma_reset_rings();
      $display("PASS DMA STOP drain, MMIO END_SESSION and AXI errors");
    end
  endtask

  task check_dma_empty_rx;
    // Use the same fresh secure setup as the empty A2 transport case.
    @(negedge s_axi_aclk);
    s_axi_aresetn = 0;
    repeat (20) @(posedge l_clk);
    @(negedge s_axi_aclk);
    s_axi_aresetn = 1;
    repeat (30) @(posedge l_clk);
    bind_secure();
    put_security(2, 3, 7);
    put_context(0, 31, 1, 255, 1);
    dma_begin();
    put_frame(0, 1, 1, 'h21);
    generate_peer(0);
    put_event(2, 124, 0);
    play_peer();
    dma_get_cq(2);
    dma_get_cq(3);
    if ({dma_receipt[2], dma_receipt[3]} !== 64'd0 ||
        dma_receipt[4][28] !== 1'b0 || dma_memory.rx_commits != 0)
      $fatal(1, "header-only RX receipt allocated a payload slot");
    expect_word('h624, 0);
    expect_word('h0a4, 0);
    $display("PASS DMA header-only RX with no payload slot");
    // Reuse the descriptor with a fresh window. AW and W arrive on
    // consecutive edges so the STOP write cuts exactly at EVENT_PREP.
    wr('h210, 2);
    desc[1][31:16] = 125;
    desc[4] = abs_now32_src + 3000;
    desc[5] = desc[4] + 1450;
    desc[7] = desc[4] - 200;
    desc[8] = desc[4] + 2600;
    start_command(10);
    wait (io.state == io.TIME_CAPTURE);
    wr('h0b0, 778);
    finish_command(6);
    stop_session(2, 0, 1, 0, 778, 124);
    $display("PASS STOP rejects EVENT_PREP and preserves the last accepted tag");

    // This time a protected payload owns a real RX slot across the cut.
    wr('h0d8, 1);
    put_context(0, 31, 1);
    put_security();
    put_frame(0, 1, 0, 'h21);
    put_frame(1, 1, 1, 'h22);
    generate_peer();
    put_event(1, 126, 1);
    dma_get_cq(2);
    put_event(2, 127, 1);
    play_peer();
    dma_hold_b = 1;
    wait (dma_memory.b_pending);
    if (io.slot_frame == 0 || io.needs_retire == 0) $fatal(1, "missing held payload");
    wr('h0b0, 779);
    dma_hold_b = 0;
    stop_session(2, 0, 1, 0, 779, 127);
    get_result(2);
    get_result(3);
    if (dma_receipt[2][31] !== 1 || dma_receipt[2][10:0] !== 4 ||
        dma_memory.mem[10240] !== 'h54535251 || rx_observation_valid_src != 0)
      $fatal(1, "STOP did not publish and retire the protected payload");
    $display("PASS STOP with retained encrypted RX payload");
  endtask

  initial begin
    if ($value$plusargs("link_rate=%d", link_rate)) begin
      if (link_rate < 1 || !SECURE) $fatal(1, "invalid link rate");
      fast_clock = 1;
    end
    repeat (10) @(negedge s_axi_aclk);
    s_axi_aresetn = 1;
    repeat (30) @(posedge l_clk);
    if (!DMA) $fatal(1, "HP1 DMA required");
    if ($test$plusargs("dma_checks")) begin
      check_dma();
      if (secure_case) check_dma_empty_rx();
      $finish;
    end
    if ($test$plusargs("transport_irq")) begin
      check_transport_irq();
      $finish;
    end
    if (PUBLIC_PAIRING) begin
      if ($test$plusargs("entropy_failure")) check_entropy_ingress();
      else check_security_subsystem();
      $finish;
    end
    if (TIMED_PHY) begin
      if ($test$plusargs("instant_wrap")) begin
        // Seed the observer before anchoring the epoch, then keep its real
        // per-pair clock running across the low-word carry.
        @(negedge l_clk);
        rx.observation_pairs_src = 64'h01234567ffff0000;
      end
      check_timed_phy();
      $finish;
    end
    if (RECONFIG) begin
      check_phy_reconfigure();
      $finish;
    end
    if ($test$plusargs("fast_rx")) begin
      check_fast_rx();
      $finish;
    end
    if ($test$plusargs("access16")) begin
      link_rate = 3;
      check_access16();
      if (!$value$plusargs("link_rate=%d", link_rate)) $fatal(1, "missing connection rate");
    end
    if (secure_case) begin
      if ($value$plusargs("ccm_case=%s", ccm_case)) begin
        corrupt_tag = 0;
        bind_secure();
        case (ccm_case)
          "upgrade": check_upgrade();
          "start_handoff": begin
            put_context(0, 31, 1);
            hold_plain_security_start();
            put_security(2, 0, 1);
            receive_first_protected(PEER_CCM_WIRE);
          end
          "first_install": check_first_install();
          "retransmit": check_retransmission();
          "empty": check_empty();
          "lookahead": check_lookahead();
          "resident": check_resident(0);
          "resident_remote": check_resident(0, 1);
          "resident_mic": check_resident(1);
          "switch_stop": check_switch_stop(0);
          "switched_stop": check_switch_stop(1);
          "migration": check_migration();
          "switch_fence": check_switch_fence();
          "revoke": check_revoke();
          "seal_abort": check_abort(1);
          "cipher_abort": check_abort(0);
          default: $fatal(1, "unknown CCM case %s", ccm_case);
        endcase
        $display("PASS CCM scenario %s", ccm_case);
      end else secure_session();
      $finish;
    end
    // Place the first two access events on opposite sides of the low-word wrap.
    @(negedge l_clk);
    rx.observation_pairs_src = 64'h00000010_fffff900;
    configure_rx(0);
    expect_word(0, 'h31494c53);
    expect_word(4, 'h10001);
    expect_word('h1b8, 'h800);
    expect_word('h2ac, MASK_TAIL);
    wr('h080, 41);
    poll('h084, -1, 41);
    wr('h0dc, 1, 2);
    wr('h1000, 0, 2);
    wr('h060, 1, 2);
    wr('h064, 16, 2);
    wr('h068, 1, 2);
    expect_word('h2000, 0);
    expect_word('h180, 'h32544c53);
    expect_word('h184, io.snap_now[31:0]);
    expect_word('h088, 0);
    expect_word('h188, now_src[63:32]);
    expect_word('h18c, base_src[31:0]);
    expect_word('h190, base_src[63:32]);
    expect_word('h1a0, 0);
    expect_word('h1a4, 0);
    expect_word('h194, EPOCH[31:0]);
    expect_word('h198, EPOCH[63:32]);
    expect_word('h19c, 5);
    $display("PASS identification and coherent time snapshot");
    wr('h128, 3);
    wr('h0d8, 1);
    expect_word('h0d8, 1);
    put_context(0, 11, 0);
    put_frame(0, 0, 0, 'h21);
    put_event(4, 100, 0);
    event_result(100, 1);
    loopback = 1;
    put_event(1, 101, 0);
    event_result(101, 1);
    loopback = 0;
    receive_result(101, 0);
    desc[0] = 'h32454c53;
    desc[1] = (104 << 16) | (3 << 3);
    desc[2] = 77;
    desc[3] = 0;
    desc[4] = abs_now32_src + 3000;
    desc[5] = abs_now32_src + 5000;
    desc[6] = 0;
    desc[7] = abs_now32_src + 1000;
    desc[8] = abs_now32_src + 5200;
    desc[9] = 2000;
    submit(10, 0);
    poll('h12c, 3, 2);
    get_result(2);
    if (receipt[0] !== ('h60000000 | 104)) $fatal(1, "scan event %h", receipt[0]);
    desc[0] = 'h32454c53;
    desc[1] = (105 << 16) | (3 << 3);
    desc[2] = 77;
    desc[3] = 0;
    desc[4] = abs_now32_src + 2500;
    desc[5] = abs_now32_src + 3500;
    desc[6] = 0;
    desc[8] = abs_now32_src + 3700;
    desc[9] = 2000;
    desc[7] = desc[4] - 1900;
    submit(10, 1);
    if (dma_receipt[3] !== 26) $fatal(1, "event rejection reason");
    desc[7] = abs_now32_src - 10;
    submit(10, 8);
    if (dma_receipt[3] !== 7) $fatal(1, "event rejection reason");
    $display("PASS retained access TX and RX payload retirement");
    stop_session(1, 0, 0, 0, 0, 104);
    wr('h128, 3);
    wr('h0d8, 1);
    put_context(0, 12, 0);
    put_frame(0, 0, 0, 'h21);
    desc[0] = 'h32454c53;
    desc[1] = (103 << 16) | (2 << 3) | (1 << 10);
    desc[2] = (77 << 16) | 77;
    desc[3] = 'h21;
    desc[4] = abs_now32_src + 900;
    desc[5] = abs_now32_src + 2350;
    desc[6] = 0;
    desc[7] = abs_now32_src + 700;
    desc[8] = abs_now32_src + 3500;
    desc[9] = 0;
    submit(10, 1);
    if (dma_receipt[3] !== 26) $fatal(1, "event rejection reason");
    put_event(4, 102, 0);
    ctl(3, 102, 0);
    poll('h12c, 3, 2);
    get_result(2);
    if (receipt[0][25:16] !== {6'd19, 4'd2} || receipt[0][28]) $fatal(1, "cancel before take");
    ctl(2, 'h21, 0);
    ctl(1, 'h10, 0);
    end_binding();
    modifying_token = 0;
    expect_word('h0d8, 0);
    wr('h128, 3);
    wr('h0d8, 1);
    put_context(0, 14, 0);
    put_frame(0, 0, 0, 'h21);
    end_binding();
    modifying_token = 0;
    expect_word('h0d8, 0);
    wr('h128, 3);
    wr('h0d8, 1);
    put_context(0, 13, 0);
    put_frame(0, 0, 0, 'h21);
    // The preceding binding with event 102 was ended. This binding has
    // commands but no EVENT, as in the post-reload recovery probe.
    stop_session(2, 0, 0, 0, 0, 0);
    $display("PASS cancellation, object release, end session and configuration clear");
    // A fresh source session changes the physical PHY configuration.
    @(negedge s_axi_aclk);
    s_axi_aresetn   = 0;
    modifying_token = 0;
    repeat (20) @(posedge l_clk);
    s_axi_aresetn = 1;
    repeat (30) @(posedge l_clk);
    configure_rx(1);
    max_frame_loopback();
    generate_peer();
    wr('h128, 5);
    wr('h0d8, 1);
    expect_word('h0d8, 1);
    put_context(0, 31, 1);
    wr('h2a0, 1);
    rd('h2a4, value);
    if ((value & 'h7fff) !== 'h1001) $fatal(1, "expected pinned schedule %h", value);
    // Resident slots keep their binding until the switch acknowledges.
    ctl(1, 'h10, 0, SECURE ? 3 : 0);
    poll('h2a4, 'h1ff, 'h110);
    if (SECURE) ctl(1, 'h10, 0);
    put_context(1, 47, 1);
    if (rx_active_slot_queue !== 1 || rx_lmac_connection_src !== 47)
      $fatal(1, "slot 1 identity %d %h", rx_active_slot_queue, rx_lmac_connection_src);
    for (integer slot_id = 2; slot_id < 8; slot_id++) begin
      put_context(slot_id, 64 + slot_id, 1);
      ctl(1 | ((slot_id - 1) << 8), 'h10 + slot_id - 1, 0);
      switch_slot(slot_id, 64 + slot_id);
    end
    ctl(1 | (7 << 8), 'h17, 0);
    switch_slot(0, 0);
    put_context(0, 31, 1);
    if (rx_active_slot_queue !== 0 || rx_lmac_connection_src !== 31)
      $fatal(1, "slot 0 return identity %d %h", rx_active_slot_queue, rx_lmac_connection_src);
    $display("PASS eight bidirectional context slots and return");
    put_frame(0, 1, 0, 'h21);
    put_frame(1, 1, 1, 'h22);
    put_event(1, 110, 1);
    event_result(110, 1);
    put_event(2, 111, 1);
    play_peer();
    event_result(111, 0);
    receive_result(111, 1);
    $display("PASS conditional reply at 500 pairs with peer ACK and link sequence");
    wr('h0e0, 1);
    get_result(4);
    if (receipt[0][27:16] !== {2'd2, 6'd24, 4'd4}) $fatal(1, "fault %h", receipt[0]);
    stop_session(2, 1);
    $display("PASS STOP modes, host fault, quarantine and clear");
    $finish;
  end
  initial
    if (!$test$plusargs("dma_checks") && !PUBLIC_PAIRING && (RECONFIG || secure_case)) begin
      // The long frame also takes longer to serialize and replay before the reply is due.
      #(RECONFIG || $test$plusargs(
          "ccm_case=resident"
      ) ? 16000000 : DAC_CHECK ? 16000000 : LONG_PEER ? 8000000 : 5000000);
      $fatal(
          1,
          "secure timeout command=%d state=%d execution=%d coordinator=%d arm=%d crypto=%b frame=%b count=%d",
          token, io.state, io.execution, io.coordinator.state, io.reply_executor.state,
          rx.i_phy_queue.crypto_idle, io.frame_valid, peer_count);
    end
  initial begin
    #(PUBLIC_PAIRING ? 250000000 : 60000000);
    $fatal(1, "timeout state %d exec %d token %d", io.state, io.execution, token);
  end
endmodule

// Isolate the dual-clock PHY mailbox from the retained DMA configuration.
module tb_transport_payload;
  reg cpuclk = 0, lclk = 0, clock_run = 1;
  always #4.7 cpuclk = ~cpuclk;
  always #62.5 if (clock_run) lclk = ~lclk;
  reg psresetn = 0, raw_reset = 0, fir = 0, vi = 0, vq = 0, phase = 0;
  reg [3:0] mask = 3;
  reg [15:0] di = 0, dq = 0;
  reg [11:0] awaddr = 0, araddr = 0;
  reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  reg [31:0] wdata = 0;
  reg [ 3:0] wstrb = 15;
  wire awready, wready, bvalid, arready, rvalid;
  wire [1:0] bresp, rresp;
  wire [31:0] rdata;
  sle_pl_io_rx_control dut (
      .s_axi_aclk(cpuclk),
      .s_axi_aresetn(psresetn),
      .s_axi_awaddr(awaddr),
      .s_axi_awvalid(awvalid),
      .s_axi_awready(awready),
      .s_axi_wdata(wdata),
      .s_axi_wstrb(wstrb),
      .s_axi_wvalid(wvalid),
      .s_axi_wready(wready),
      .s_axi_bresp(bresp),
      .s_axi_bvalid(bvalid),
      .s_axi_bready(bready),
      .s_axi_araddr(araddr),
      .s_axi_arvalid(arvalid),
      .s_axi_arready(arready),
      .s_axi_rdata(rdata),
      .s_axi_rresp(rresp),
      .s_axi_rvalid(rvalid),
      .s_axi_rready(rready),
      .l_clk(lclk),
      .raw_adc_reset(raw_reset),
      .actual_enable_mask(mask),
      .fir_active(fir),
      .valid_i(vi),
      .valid_q(vq),
      .data_i(di),
      .data_q(dq)
  );
  integer input_fd, output_fd, got, ii, qq, feed_index = 0, current_index = 0;
  reg feed = 0, word_active = 0;
  reg [63:0] feed_origin;
  string input_name, output_name;
  always @(negedge lclk) begin
    phase = ~phase;
    vi = phase;
    vq = phase;
    word_active = 0;
    if (phase) begin
      if (feed) begin
        got = $fscanf(input_fd, "%d %d\n", ii, qq);
        if (got == 2) begin
          di = ii;
          dq = qq;
          current_index = feed_index;
          feed_index = feed_index + 1;
          word_active = 1;
        end else begin
          if (got != -1) $fatal(1, "bad IQ input");
          feed = 0;
          di   = 0;
          dq   = 0;
        end
      end else begin
        di = 0;
        dq = 0;
      end
    end
  end
  always @(posedge lclk) begin
    if (word_active && vi && current_index == 0)
      feed_origin = dut.observation_pairs_src - dut.source_base;
  end
  integer seq = 0, checks = 0, cycles = 0, n, j;
  reg [31:0] value, ack;
  reg [767:0] old_snapshot;
  always @(posedge cpuclk) begin
    cycles <= cycles + 1;
    if (cycles > 12000000) $fatal(1, "bounded timeout");
  end
  task check(input bit okay, input string why);
    begin
      checks = checks + 1;
      if (okay !== 1'b1) $fatal(1, "%s", why);
    end
  endtask
  task wr(input [11:0] addr, input [31:0] data, input [1:0] expected);
    begin
      @(negedge cpuclk);
      awaddr  = addr;
      wdata   = data;
      awvalid = 1;
      wvalid  = 0;
      bready  = 0;
      do @(posedge cpuclk); while (!awready);
      @(negedge cpuclk);
      awvalid = 0;
      wvalid  = 1;
      do @(posedge cpuclk); while (!wready);
      @(negedge cpuclk);
      wvalid = 0;
      while (!bvalid) @(negedge cpuclk);
      check(bresp == expected, "write response");
      bready = 1;
      @(negedge cpuclk);
      bready = 0;
    end
  endtask
  task rd(input [11:0] addr, output [31:0] data);
    begin
      @(negedge cpuclk);
      araddr  = addr;
      arvalid = 1;
      rready  = 0;
      do @(posedge cpuclk); while (!arready);
      @(negedge cpuclk);
      arvalid = 0;
      while (!rvalid) @(negedge cpuclk);
      check(rresp == 0, "read response");
      data = rdata;
      repeat (2) begin
        @(negedge cpuclk);
        check(rvalid && rdata == data, "held read response");
      end
      rready = 1;
      @(negedge cpuclk);
      rready = 0;
    end
  endtask
  task cmd(input integer op, input integer result);
    reg previous_owner;
    begin
      previous_owner = dut.owner_epoch_valid_cpu;
      seq = seq + 1;
      wr(12'h010, (seq << 8) | op, 0);
      if (op == 1 || op == 2 || op == 3)
        check(!dut.owner_epoch_valid_cpu, "ownership-changing command revokes TX while pending");
      if (op == 7 && previous_owner)
        check(dut.owner_epoch_valid_cpu, "ordinary PHY_READ does not revoke TX ownership");
      value = 1;
      n = 0;
      while (value[0] && n < 30000) begin
        rd(8, value);
        n = n + 1;
      end
      check(!value[0], "command completed");
      rd(12, ack);
      check(ack == ((seq << 8) | result), "matching ACK/result");
    end
  endtask
  task waveform;
    begin
      input_fd = $fopen(input_name, "r");
      if (!input_fd) $fatal(1, "open IQ");
      feed_index = 0;
      feed = 1;
      while (feed) @(negedge cpuclk);
      $fclose(input_fd);
      // Allow the parser and queue to finish even a 2047-byte copy.
      repeat (5000) @(negedge lclk);
    end
  endtask
  string vector_dir;
  integer source_cycles = 0, writes = 0, pops = 0, total_pops = 0, last_write = -1;
  integer copy_length = 0, epoch = 900, case_id = 0;
  reg tracking = 0, copy_failed = 0;
  reg [63:0] copy_sample, copy_segment;
  reg [1:0] copy_phase;
  always @(posedge lclk) begin
    source_cycles = source_cycles + 1;
    if (dut.state_src == 1 && dut.cmd_command_src == 7 && dut.phy_frame_valid_src &&
            !dut.phy_cancel_src) begin
      writes = 0;
      pops = 0;
      tracking = 1;
      copy_failed = 0;
      copy_length = dut.phy_frame_length_src;
      copy_sample = dut.phy_frame_sample_src;
      copy_segment = dut.phy_frame_segment_src;
      copy_phase = dut.phy_frame_phase_src;
    end
    if (tracking && dut.phy_cancel_src) copy_failed = 1;
    if (dut.phy_ram_we_src && dut.source_resetn && !dut.phy_cancel_src &&
            dut.phy_frame_valid_src) begin
      check(!dut.window_ready_cpu && !dut.read_pending_cpu && !dut.window_read_cpu,
            "RAM writer owns snapshot exclusively");
      check(dut.phy_ram_waddr_src == writes, "ordered RAM writes without address wrap");
      writes = writes + 1;
      last_write = source_cycles;
    end
    if (dut.phy_frame_pop_src) begin
      pops = pops + 1;
      total_pops = total_pops + 1;
      check(tracking && !copy_failed && pops == 1, "exactly one successful POP");
      check(writes == (copy_length + 3) / 4, "POP after complete RAM copy");
      if (copy_length != 0) check(last_write < source_cycles, "final RAM write lands before POP");
    end
    if (tracking && dut.state_src == 10) begin
      if (copy_failed) check(dut.result_src != 0 && pops == 0, "failed copy no successful ACK/POP");
      else check(dut.result_src == 0 && pops == 1, "successful ACK after sole POP");
      tracking = 0;
    end
    if (dut.state_src >= 12 && dut.state_src <= 15 && !dut.phy_cancel_src) begin
      check(
          dut.phy_frame_valid_src && dut.phy_frame_length_src == copy_length &&
                    dut.phy_frame_sample_src == copy_sample && dut.phy_frame_segment_src ==
                    copy_segment && dut.phy_frame_phase_src == copy_phase,
          "lane descriptor held through copy/seal/pop");
      if ((dut.health_word & 32'h9c) == 0)
        check(dut.owner_epoch_valid_cpu, "long PHY_READ retains TX owner");
    end
    if (dut.source_resetn) begin
      check(
          dut.rx_absolute_now_src == dut.observation_pairs_src &&
                    dut.rx_source_base_src == dut.source_base,
          "Frequency offset leaves the absolute domain unchanged");
      check(
          dut.rx_ev_header_ok_src == (dut.phy_live_src ? dut.ev_header_ok_raw : 0) &&
                    dut.rx_ev_body_ok_src == (dut.phy_live_src ? dut.ev_body_ok_raw : 0) &&
                    dut.rx_ev_body_fail_src == (dut.phy_live_src ? dut.ev_body_fail_raw : 0) &&
                    dut.rx_ev_truncated_src == (dut.phy_live_src ? dut.ev_truncated_raw : 0),
          "Frequency offset updates the verdict for each lane");
    end
  end
  function [7:0] payload(input integer a);
    payload = ((73 * a) ^ (a >> 3) ^ (a >> 8) ^ 'h5a) & 255;
  endfunction
  function [31:0] expected_word(input integer a, input integer length);
    integer b;
    begin
      expected_word = 0;
      for (b = 0; b < 4; b = b + 1) if (a + b < length) expected_word[b*8+:8] = payload(a + b);
    end
  endfunction
  task read_error(input [11:0] addr);
    begin
      @(negedge cpuclk);
      araddr  = addr;
      arvalid = 1;
      rready  = 0;
      do @(posedge cpuclk); while (!arready);
      @(negedge cpuclk);
      arvalid = 0;
      while (!rvalid) @(negedge cpuclk);
      check(rresp == 2 && rdata == 0, "inaccessible window/reserved/misaligned read");
      rready = 1;
      @(negedge cpuclk);
      rready = 0;
    end
  endtask
  task configure_session(input bit conn, input bit wide);
    begin
      if (epoch != 900) begin
        cmd(2, 0);
        read_error('h100);
        cmd(3, 0);
      end
      epoch = epoch + 1;
      wr('h01c, 1, 0);
      wr('h014, epoch, 0);
      wr('h018, 0, 0);
      cmd(1, 0);
      wr('h07c, conn ? (wide ? 32'h0366a275 : 32'h0166a275) : 32'h00ffffff, 0);
      wr('h080, conn ? 32'ha1551234 : 32'h00555555, 0);
      wr('h078, 77, 0);
      cmd(6, 0);
      repeat (100) @(negedge lclk);
      check(dut.owner_epoch_valid_cpu, "configured PHY owner");
    end
  endtask
  task send_case(input integer id);
    begin
      input_name = $sformatf("%s/iq-%0d.txt", vector_dir, id);
      waveform();
    end
  endtask
  task verify_window(input integer length, input integer flags);
    integer a;
    begin
      rd('h100, value);
      check(value == 'h10003, "full frame version");
      rd('h104, value);
      check(value == flags, $sformatf("flags got=%08x expect=%08x CRC=%0d,%0d,%0d",value,flags,dut.phy_crc12_src,dut.phy_crc24_src,dut.phy_crc32_fail_src));
      rd('h108, value);
      check(value == epoch, "epoch identity");
      rd('h128, value);
      check(value == length, "full declared length");
      rd('h134, value);
      check(value == seq, "snapshot command identity");
      if (flags != 0) begin
        rd('h118, value);
        check(value == copy_sample[31:0], "snapshot selected sample");
        rd('h120, value);
        check(value == copy_segment[31:0], "snapshot selected segment");
        rd('h130, value);
        check(value == copy_phase, "snapshot selected phase");
      end
      for (a = 0; a < 512; a = a + 1) begin
        rd('h160 + 4 * a, value);
        check(value === expected_word(4 * a, length), $sformatf(
              "payload/tail length=%0d word=%0d got=%08x", length, a, value));
      end
      $display("CASE fullpayload id=%0d length=%0d flags=%0d epoch=%0d seq=%0d", case_id, length,
               flags, epoch, seq);
      case_id = case_id + 1;
    end
  endtask
  // modes: AR at commit, RAM pending at commit, held R, final R handshake.
  task collision(input integer mode, input integer op, input [11:0] addr);
    reg toggle_before;
    reg [31:0] held;
    begin
      toggle_before = dut.req_toggle_cpu;
      if (mode >= 2) begin
        @(negedge cpuclk);
        araddr  = addr;
        arvalid = 1;
        rready  = 0;
        do @(posedge cpuclk); while (!arready);
        @(negedge cpuclk);
        arvalid = 0;
        while (!rvalid) @(negedge cpuclk);
      end
      @(negedge cpuclk);
      awaddr  = 'h010;
      wdata   = ((seq + 1) << 8) | op;
      awvalid = 1;
      wvalid  = 0;
      bready  = 0;
      do @(posedge cpuclk); while (!awready);
      @(negedge cpuclk);
      awvalid = 0;
      wvalid  = 1;
      if (mode == 1) begin
        araddr  = addr;
        arvalid = 1;
        rready  = 0;
      end
      do @(posedge cpuclk); while (!wready);
      @(negedge cpuclk);
      wvalid = 0;
      if (mode == 1) begin
        arvalid = 0;
        check(dut.read_pending_cpu, "collision during RAM pending");
      end
      if (mode == 0) begin
        araddr  = addr;
        arvalid = 1;
        rready  = 0;
      end
      if (mode == 3) rready = 1;
      @(posedge cpuclk);
      @(negedge cpuclk);
      arvalid = 0;
      rready  = 0;
      while (!bvalid) @(negedge cpuclk);
      check(bresp == 2 && dut.req_toggle_cpu == toggle_before && dut.mb_seq_cpu == seq,
            "window read rejects ownership-changing command without dispatch");
      bready = 1;
      @(negedge cpuclk);
      bready = 0;
      if (mode != 3) begin
        while (!rvalid) @(negedge cpuclk);
        held = rdata;
        check(rresp == 0 && held == expected_word(addr - 'h160, 2047),
              "old RAM response across rejected command");
        // Even a completed exact retry during held R must leave the window alive.
        wr('h010, (seq << 8) | 7, 0);
        check(
            dut.window_ready_cpu && dut.req_toggle_cpu == toggle_before && rdata == held && rvalid,
            "exact retry preserves window and backpressured data");
        rready = 1;
        @(negedge cpuclk);
        rready = 0;
      end
      check(dut.window_ready_cpu, "rejected new command preserves old window");
    end
  endtask
  integer before_pops;
  reg [31:0] before_count;
  reg [767:0] held_header;
  initial begin
    if (!$value$plusargs("DIR=%s", vector_dir)) $fatal(1, "vector directory");
    repeat (8) @(negedge lclk);
    psresetn = 1;
    repeat (8) @(negedge lclk);
    rd(4, value);
    check(value == 'h1000c, "control version");
    read_error('h100);
    read_error('h160);
    read_error('h95c);
    configure_session(1, 0);
    cmd(7, 0);
    verify_window(0, 0);
    send_case(0);
    cmd(7, 0);
    verify_window(255, 39);
    send_case(1);
    cmd(7, 0);
    verify_window(256, 39);
    send_case(2);
    cmd(7, 0);
    before_pops = total_pops;
    held_header = dut.phy_snapshot_cpu;
    // New real RX input may fill lanes but cannot replace the sealed CPU RAM.
    send_case(3);
    verify_window(2047, 39);
    check(dut.phy_snapshot_cpu == held_header && total_pops == before_pops,
          "new RX frame cannot overwrite published snapshot");
    collision(0, 7, 'h160);
    collision(1, 1, 'h560);
    collision(2, 2, 'h95c);
    collision(3, 3, 'h95c);
    check(total_pops == before_pops, "retries/rejected commands never POP");
    read_error('h161);
    read_error('h960);
    read_error('hffc);
    read_error('h0fc);
    wr('h160, 32'hdeadbeef, 2);
    wr('h95c, 0, 2);
    cmd(7, 0);
    verify_window(1, 39);
    cmd(7, 0);
    verify_window(0, 0);
    // CRC12 and body CRC24 rejected, then a good short frame recovers.
    rd('h138, before_count);
    send_case(6);
    cmd(7, 0);
    verify_window(0, 0);
    rd('h138, value);
    check(value > before_count, "bad CRC12 counted without frame");
    rd('h13c, before_count);
    send_case(7);
    cmd(7, 0);
    verify_window(0, 0);
    rd('h13c, value);
    check(value > before_count, "bad CRC24 counted without frame");
    send_case(3);
    cmd(7, 0);
    verify_window(1, 39);
    configure_session(1, 1);
    send_case(4);
    cmd(7, 0);
    verify_window(2047, 55);
    rd('h150, before_count);
    send_case(8);
    cmd(7, 0);
    verify_window(0, 0);
    rd('h150, value);
    check(value > before_count, "bad CRC32 counted without frame");
    send_case(9);
    cmd(7, 0);
    verify_window(1, 55);
    configure_session(0, 0);
    send_case(5);
    cmd(7, 0);
    verify_window(0, 7);
    // Known-good long CRC32 frame, source clock stops just before final byte.
    configure_session(1, 1);
    send_case(4);
    held_header = dut.phy_snapshot_cpu;
    before_pops = total_pops;
    seq = seq + 1;
    wr('h010, (seq << 8) | 7, 0);
    read_error('h100);
    read_error('h160);
    wait (dut.state_src == 13 && dut.phy_copy_addr_src == 2046);
    @(negedge lclk);
    clock_run = 0;
    repeat (1200) @(negedge cpuclk);
    rd(8, value);
    check(value[0], "stopped source cannot complete final copy");
    rd(12, ack);
    check((ack >> 8) != seq, "no stale ACK for new READ");
    check(dut.phy_snapshot_cpu === held_header && total_pops == before_pops,
          "partial copy unpublished and not popped");
    rd('h95c, value);
    check(value === 0, "health fault masks the partial last word");
    rd('h06c, value);
    check(value[2], "clock fault remains live during copy");
    clock_run = 1;
    value = 1;
    n = 0;
    while (value[0] && n < 30000) begin
      rd(8, value);
      n = n + 1;
    end
    check(!value[0], "fault returns completed error after source resumes");
    rd(12, ack);
    check(ack == ((seq << 8) | 4), "final-byte copy fault ACK");
    rd('h100, value);
    check(value === 0, "fault masks the header after clock recovery");
    rd('h160, value);
    check(value === 0, "fault masks the payload after clock recovery");
    check(total_pops == before_pops, "fault never POPs");
    cmd(2, 0);
    cmd(3, 0);
    $display("PASS_FULLPAYLOAD checks=%0d cycles=%0d windows=%0d pops=%0d", checks, cycles,
             case_id, total_pops);
    $finish;
  end
endmodule
