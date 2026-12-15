// SPDX-License-Identifier: AGPL-3.0-only
// PL I/O PHY control, epoch observation and source-clock health mailbox.
// Only the exclusive kernel owner requests FLUSH after STOP.
module sle_pl_io_rx_control #(
    // Optional retained queue diagnostics. RX mailbox opcodes 8..11 are reserved.
    parameter integer RETAINED_DIAGNOSTICS = 0,
    parameter integer REPLY_ADMISSION = 0,
    parameter integer RX_RESERVATIONS = 0,
    parameter integer RX_LMAC = 0,
    parameter integer TX_LMAC = 0,
    parameter integer SECURITY = 0,
    parameter integer CONTEXT_COUNT = 1,
    parameter integer MULTIRATE_RX = 0,
    parameter integer FT2_RX = 0,  // Reserved for existing named instantiations.
    parameter integer FT2_LINK = 0,
    parameter integer LONG_TX = 0,
    parameter integer MULTIRATE_LINK = 0,
    parameter integer RX_RETAIN_SLOTS = 0,
    parameter integer RETAINED_IO_ONLY = 0,
    parameter integer OBJECT_ID_WIDTH = 64,
    parameter integer GROUP_AGGREGATE = 0,
    parameter integer BRAM_CONTEXT = 0,
    parameter integer SECURITY_COUNTERS = 1,
    parameter integer CHECK_DUPLICATE_IN_HW = 1,
    parameter SHARED_AES = 0
) (
    // Fast clock request {scrub, next, key, block}; reply {cleared, grant, valid, result}.
    output wire [257:0] ccm_aes_request,
    input wire [130:0] ccm_aes_reply,
    // verilog_format: off
  (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF S_AXI, ASSOCIATED_RESET s_axi_aresetn" *)
  (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
  input wire s_axi_aclk,
  (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
  (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *)
  input wire s_axi_aresetn,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWADDR" *) input wire [11:0] s_axi_awaddr,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWVALID" *) input wire s_axi_awvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWREADY" *) output wire s_axi_awready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WDATA" *) input wire [31:0] s_axi_wdata,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WSTRB" *) input wire [3:0] s_axi_wstrb,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WVALID" *) input wire s_axi_wvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WREADY" *) output wire s_axi_wready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BRESP" *) output reg [1:0] s_axi_bresp,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BVALID" *) output reg s_axi_bvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BREADY" *) input wire s_axi_bready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARADDR" *) input wire [11:0] s_axi_araddr,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARVALID" *) input wire s_axi_arvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARREADY" *) output wire s_axi_arready,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RDATA" *) output reg [31:0] s_axi_rdata,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RRESP" *) output reg [1:0] s_axi_rresp,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RVALID" *) output reg s_axi_rvalid,
  (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RREADY" *) input wire s_axi_rready,
  (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH, PortWidth 1" *)
  (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
  output reg irq,
  // verilog_format: on
    // Same AXI clock as Transport. A high-rate receiver exclusively owns the parser
    // and its public snapshot until STOP has acknowledged source cancellation.
    input wire rx_fast_permit_cpu,
    input wire rx_reconfig_permit_cpu,
    input wire rx_timed_change_src,
    input wire [1:0] rx_timed_target_src,
    output wire rx_timed_legal_cpu,
    output wire rx_timed_legal_src,
    output wire rx_timed_ready_src,
    input wire rx_timed_change_cpu,
    input wire [1:0] rx_timed_target_cpu,
    output wire rx_fast_exclusive_cpu,
    output wire rx_ft1_a2_16_cpu,
    output wire rx_ft2_link_cpu,
    rx_ft2_link_src,
    rx_ft2_pilot4_src,
    output wire [23:0] rx_ft2_lid_cpu,
    output wire [31:0] rx_ft2_last32_src,
    output wire [1:0] rx_link_rate_cpu,
    rx_link_rate_src,
    input wire [720:0] rx_lmac_security_src,
    input wire  rx_lmac_destroy_src,
    input wire  sec_tx_job_src,
    output wire  sec_tx_job_ready_src,
    output wire  sec_tx_job_reject_src,
    output wire  sec_tx_cached_src,
    output wire  sec_tx_cache_slot_src,
    input wire [63:0] sec_tx_id_src,
    input wire [95:0] sec_tx_ref_src,
    input wire [10:0] sec_tx_length_src,
    input wire  sec_tx_byte_valid_src,
    input wire  sec_tx_byte_last_src,
    input wire [7:0] sec_tx_byte_data_src,
    output wire  sec_tx_byte_ready_src,
    output wire  sec_tx_result_valid_src,
    output wire  sec_tx_result_failed_src,
    input wire  sec_tx_result_ack_src,
    input wire  sec_tx_read_src,
    input wire [10:0] sec_tx_read_index_src,
    output wire  sec_tx_read_ready_src,
    output wire  sec_tx_read_valid_src,
    output wire [7:0] sec_tx_read_data_src,
    input wire  sec_tx_read_accept_src,
    input wire  sec_tx_access_settled_src,
    // Queue-local ordered FREEZE bundle on l_clk.
    output wire rx_freeze_queue,
    rx_freeze_keep_window_queue,
    output wire io_resetn_src,
    output wire io_clock_fault_cpu,
    input wire l_clk,
    input wire raw_adc_reset,
    input wire [3:0] actual_enable_mask,
    input wire fir_active,
    input wire valid_i,
    input wire valid_q,
    input wire [15:0] data_i,
    input wire [15:0] data_q,
    // TX owner seam, already in s_axi_aclk; never export a raw l_clk bus.
    output wire [63:0] owner_epoch_cpu,
    output wire owner_epoch_valid_cpu,
    // reply executor seam. These are l_clk-domain outputs and may only be
    // connected to consumers clocked by this same axi_ad9361/l_clk net (the
    // sle_phy_tx_mmio dac_clk side). They are not CDC-safe for any other clock.
    output wire [63:0] rx_now_src,
    output wire rx_now_valid_src,
    output wire [63:0] rx_absolute_now_src,
    output wire rx_absolute_valid_src,
    output wire [63:0] rx_source_base_src,
    output wire [63:0] rx_epoch_src,
    output wire rx_epoch_valid_src,
    output wire [3:0] rx_ev_header_ok_src,
    output wire [3:0] rx_ev_body_ok_src,
    output wire [3:0] rx_ev_body_fail_src,
    output wire [3:0] rx_ev_truncated_src,
    output wire [79:0] rx_ev_info_src,
    output wire [255:0] rx_ev_sync_src,
    // Same l_clk return; valid/allow belong to one sealed lane candidate.
    input wire [3:0] rx_publish_valid_src,
    input wire [199:0] rx_publish_allow_src,
    // RETAINED only, all on l_clk. Close SEARCH admission, continue old groups.
    input wire rx_reservation_enable_src,
    input wire rx_reply_groups_drained_src,
    output reg rx_groups_drained_src,
    output wire rx_processing_drained_src,
    output wire rx_processing_quiet_queue,
    // Source-only context fences: drained permits DESTROY to be sent; erased
    // confirms the subsequent source plaintext scrub, never queue SEC state.
    output wire rx_secure_drained_src,
    rx_mic_blocked_src,
    input wire rx_erase_write_src,
    input wire [(LONG_TX ? 14 : 11):0] rx_erase_address_src,
    input wire [103:0] rx_candidate_meta_src,
    output wire [103:0] rx_candidate_restore_src,
    input wire rx_retained_schedule_queue,
    output wire [2:0] rx_active_slot_queue,
    input wire rx_switch_request_queue,
    rx_switch_idle_queue,
    input wire [2:0] rx_switch_slot_queue,
    output wire rx_switch_accept_queue,
    output wire rx_context_drained_source,
    output wire rx_context_erased_source,
    output wire [63:0] rx_event_epoch_queue,
    output wire [63:0] rx_event_end_queue,
    // SEC/LMAC per-lane byte taps and segment tags share l_clk with the verdicts.
    output wire [3:0] rx_tap_byte_valid_src,
    output wire [31:0] rx_tap_byte_data_src,
    output wire [43:0] rx_tap_byte_index_src,
    output wire [255:0] rx_ev_segment_src,
    output wire rx_crc32_src,
    output wire rx_cancel_src,
    output reg rx_gap_src,
    // RETAINED internal seam, s_axi_aclk only. Caller registers request toggle AND
    // arguments, holds them until ack matches, and fences snapshot reads before
    // the next COPY. Ops/codes are defined by sle_phy_rx_frame_queue. No MMIO ABI
    // is added here: ownership attaches its validated object commands to this seam.
    input wire rx_slot_request_cpu,
    input wire [2:0] rx_slot_op_cpu,
    input wire rx_slot_index_cpu,
    input wire [31:0] rx_slot_generation_cpu,
    output reg rx_slot_ack_cpu,
    output reg [1:0] rx_slot_code_cpu,
    input wire rx_slot_read_cpu,
    input wire [8:0] rx_slot_addr_cpu,
    output wire [31:0] rx_slot_data_cpu,
    output wire [767:0] rx_slot_snapshot_cpu,
    // l_clk-local registered publication/ownership facts for phases 3/4. These
    // are NOT asynchronous status inputs for AXI. Phase 4 must hold publication
    // metadata through its own acknowledgement before exporting it across CDC.
    output wire [1:0] rx_slot_held_src,
    output wire [1:0] rx_slot_exhausted_src,
    output wire [31:0] rx_slot_generation0_src,
    output wire [31:0] rx_slot_generation1_src,
    output wire rx_slot_published_src,
    output wire rx_slot_published_index_src,
    output wire rx_slot_oldest_src,
    // Phase 3: source-registered l_clk owner seam. See queue port contract.
    // The phase-4 EVENT coordinator installs the token/window before RX/ARM
    // and drains before changing context. The queue classifies each s_valid
    // group as window/other; it does not identify the transmitter.
    input wire rx_reserve_request_src,
    input wire [63:0] rx_lmac_event_end_src,
    input wire [3:0] rx_reserve_token_src,
    input wire [1:0] rx_reserve_mask_src,
    output wire rx_reserve_ready_src,
    output wire rx_reserve_done_src,
    output wire [3:0] rx_credit_token_queue,
    output wire [3:0] rx_credit_token_src,
    output wire [1:0] rx_credit_mask_src,
    output wire [1:0] rx_reservation_ok_src,
    input wire [1:0] rx_observation_retire_src,
    output wire rx_retire_ready_src,
    output wire rx_retire_done_src,
    output wire [1:0] rx_retire_code_src,
    input wire [3:0] rx_observation_token_src,
    input wire [31:0] rx_observation_window_open_src,
    input wire [31:0] rx_observation_window_close_src,
    output wire rx_observation_self_src,
    input wire rx_failure_valid_src,
    input wire rx_failure_crc_src,
    input wire [63:0] rx_failure_anchor_src,
    input wire [23:0] rx_failure_terminal_low_src,
    input wire [19:0] rx_failure_info_src,
    output wire [15:0] rx_capacity_drops_src,
    output wire [1:0] rx_observation_valid_src,
    output wire [10:0] rx_observation_length0_src,
    rx_observation_length1_src,
    output wire [127:0] rx_observation0_src,
    output wire [127:0] rx_observation1_src,
    output wire [23:0] rx_ev_terminal_low_src,
    // RETAINED stop STOP cut from the IO coordinator, both l_clk registers.
    // Unconnected (non-RETAINED) they are tied low and the queue is unchanged.
    input wire rx_freeze_src,
    input wire rx_freeze_keep_window_src,
    input wire rx_lmac_enable_src,
    rx_lmac_reset_src,
    rx_lmac_install_src,
    rx_lmac_initial_sn_src,
    rx_lmac_initial_nesn_src,
    rx_lmac_allow_src,
    rx_lmac_before_end_src,
    input wire [63:0] rx_lmac_connection_src,
    output wire rx_lmac_ready_src,
    rx_lmac_quiet_src,
    output wire [175:0] rx_lmac_state_src,
    output wire [79:0] rx_lmac_counters_src,
    input wire rx_lmac_bidirectional_src,
    input wire [6:0] rx_lmac_event_seed_src,
    input wire rx_lmac_reserve_src,
    rx_lmac_seal_src,
    rx_lmac_prepare_src,
    rx_lmac_take_src,
    input wire [63:0] rx_lmac_frame_id_src,
    rx_lmac_take_id_src,
    input wire [38:0] rx_lmac_seal_counter_src,
    output wire rx_lmac_reserve_accept_src,
    rx_lmac_reserve_reject_src,
    rx_lmac_reserve_sn_src,
    output wire [38:0] rx_lmac_reserve_counter_src,
    output wire rx_lmac_seal_accept_src,
    rx_lmac_seal_reject_src,
    rx_lmac_prepare_accept_src,
    rx_lmac_prepare_reject_src,
    output wire rx_lmac_take_accept_src,
    rx_lmac_take_reject_src,
    output wire rx_lmac_current_valid_src,
    rx_lmac_current_sn_src,
    rx_lmac_lookahead_valid_src,
    rx_lmac_lookahead_sn_src,
    output wire rx_lmac_expected_nesn_src,
    output wire [63:0] rx_lmac_current_id_src,
    rx_lmac_lookahead_id_src,
    output wire rx_lmac_reply_commit_src,
    rx_lmac_reply_valid_src,
    rx_lmac_reply_nesn_src,
    output wire [63:0] rx_lmac_reply_id_src,
    // Processing-local bank map and source-local coherent reply transaction.
    input wire rx_reply_bank_queue,
    input wire [1:0] rx_reply_prepared_queue,
    output wire rx_reply_commit_src,
    rx_reply_bank_src,
    rx_reply_nesn_src,
    output wire [1:0] rx_reply_prepared_src,
    output wire [151:0] rx_reply_context_src,
    output wire rx_lmac_ack_valid_src,
    output wire [63:0] rx_lmac_acked_id_src,
    input wire rx_diag_hold_src,
    output wire [127:0] rx_diag_progress_src,
    output wire [31:0] rx_diag_queue_src,
    output wire [63:0] rx_diag_frame_src,
    output wire [10:0] rx_diag_length_src,
    output wire [31:0] rx_now32_src,
    output wire [31:0] rx_abs_now32_src,
    output wire [31:0] rx_base32_src,
    input wire [3:0] rx_transport_publish_valid_src,
    input wire [23:0] rx_transport_publish_allow_src,
    output wire rx_agg_hdr_valid_src,
    output wire [3:0] rx_agg_hdr_lanes_src,
    output wire [3:0] rx_agg_hdr_agree_lanes_src,
    output wire [3:0] rx_agg_hdr_within24_lanes_src,
    output wire [31:0] rx_agg_hdr_sync32_src,
    output wire [19:0] rx_agg_hdr_info_src,
    output wire rx_agg_body_valid_src,
    output wire [3:0] rx_agg_body_ok_lanes_src,
    output wire [3:0] rx_agg_body_fail_lanes_src,
    output wire [3:0] rx_agg_body_trunc_lanes_src,
    output wire [31:0] rx_agg_body_sync32_src,
    output wire [19:0] rx_agg_body_info_src,
    output wire [23:0] rx_agg_body_sync_low_src,
    output wire [23:0] rx_agg_terminal_low_src
);
  localparam INIT = 8'd1, STOP = 8'd2, FLUSH = 8'd3, SNAPSHOT = 8'd5,
        PHY_ENABLE = 8'd6, PHY_READ = 8'd7, SLOT_COMMAND = 8'd12;

  localparam PHY_RECONFIG = 8'd13;
  localparam OK = 8'd0, BAD_STATE = 8'd1, BAD_PROFILE = 8'd2, BAD_EPOCH = 8'd3,
        SOURCE_FAULT = 8'd4, NOT_ISOLATED = 8'd5;
  // PS startup reset only. Each domain asynchronously asserts and synchronously
  // releases. Raw ADC reset is observed as a fault.
  (* ASYNC_REG="TRUE" *) reg [1:0] reset_sync_cpu, reset_sync_src;
  always @(posedge s_axi_aclk or negedge s_axi_aresetn)
    if (!s_axi_aresetn) reset_sync_cpu <= 0;
    else reset_sync_cpu <= {reset_sync_cpu[0], 1'b1};
  always @(posedge l_clk or negedge s_axi_aresetn)
    if (!s_axi_aresetn) reset_sync_src <= 0;
    else reset_sync_src <= {reset_sync_src[0], 1'b1};
  wire cpu_resetn = reset_sync_cpu[1], source_resetn = reset_sync_src[1];
  localparam HC_IRQ_CAPABLE = 1'b1;
  localparam [11:0] HC_IRQ_STATUS = 12'h084, HC_IRQ_MASK = 12'h088, HC_IRQ_CLEAR = 12'h08c;
  reg hc_irq_done, hc_irq_mask;
  always @(posedge s_axi_aclk)
    if (!s_axi_aresetn) irq <= 1'b0;
    else irq <= hc_irq_done & hc_irq_mask;

  reg [63:0] epoch_shadow_cpu, mb_epoch_cpu;
  wire health_fault_cpu;
  wire legacy_ar_cpu = !RETAINED_IO_ONLY && s_axi_arvalid && s_axi_arready;
  // FLAGS only admits the isolation bit. Reserved bits still fault on write.
  reg flags_shadow_cpu, mb_flags_cpu;
  reg [31:0] phy_arg_shadow_cpu, mb_phy_arg_cpu;
  // A2 link context for PHY_ENABLE: {crc32[25],connect[24],lid[23:0]}, crc init.
  reg [31:0] phy_link_shadow_cpu, mb_phy_link_cpu, phy_init_shadow_cpu, mb_phy_init_cpu;
  reg [7:0] mb_command_cpu;
  // Registered with mb_command_cpu/snapshot_cpu so the TX owner seam needs no
  // 8-bit compares; same edge, so owner_epoch_valid_cpu is cycle-identical.
  // The snapshot decode is made in l_clk beside snapshot_src and crosses as one
  // more held-bundle bit (*snapshot_src/_cpu names keep the 10ns CDC bound).
  reg mb_owner_cmd_cpu, owner_ok_snapshot_src, owner_ok_snapshot_cpu;
  reg [23:0] mb_seq_cpu;
  reg req_toggle_cpu, busy_cpu;
  (* ASYNC_REG="TRUE" *)reg [1:0] req_sync_src;
  (* ASYNC_REG="TRUE" *)reg [1:0] ack_sync_cpu;
  reg ack_toggle_src, ack_seen_cpu, ack_capture_cpu;
  reg [ 7:0] result_src;
  reg [31:0] ack_word_cpu;
  reg [ 1:0] slot_ack_word_cpu;
  reg [607:0] snapshot_src, snapshot_cpu;
  reg transport_snapshot_valid_cpu;
  wire [31:0] transport_snapshot_data;
  wire transport_status_read = s_axi_araddr >= 12'h020 && s_axi_araddr <= 12'h068;
  wire transport_header_read = MULTIRATE_RX && s_axi_araddr[11:7] == 5'd2 && s_axi_araddr[6:2] < 24;
  // MULTIRATE_RX selects unbound GFSK reads. Connected rates use the same
  // digital receiver and START permission without exposing the frame window.
  localparam MULTIRATE = MULTIRATE_LINK || MULTIRATE_RX;
  localparam FT2_ACTIVE = FT2_LINK && MULTIRATE_LINK &&
                          GROUP_AGGREGATE && SECURITY && RX_LMAC && TX_LMAC && RX_RESERVATIONS;
  localparam FT1_A2_16 = MULTIRATE_LINK && GROUP_AGGREGATE && RX_LMAC && TX_LMAC && RX_RESERVATIONS;
  localparam PHY_RECONFIG_CAPABLE = FT2_ACTIVE || FT1_A2_16;
  wire [31:0] capabilities_cpu;
  wire legal_phy_write, mb_ft2_cpu, mb_ft1_a2_16_cpu;
  wire [1:0] mb_ft2_rate_cpu;
  // Publish the new LID with its captured ACK, then retain it before the
  // next command can replace the CPU mailbox. Failed commands keep the old LID.
  reg ft2_enable_ack_cpu, ft2_disable_ack_cpu;
  reg [1:0] ft2_committed_rate_cpu, ft2_rate_src;
  reg [23:0] ft2_committed_lid_cpu, connected_lid_cpu;
  reg timed_mode_valid_cpu;
  reg [3:0] timed_mode_cpu;
  reg phy_command_ack_cpu, timed_profile_legal_cpu;
  wire rx_phy_command_busy_cpu = busy_cpu && (mb_owner_cmd_cpu || mb_command_cpu == PHY_RECONFIG);
  assign rx_timed_legal_cpu = FT2_ACTIVE && timed_profile_legal_cpu && !rx_phy_command_busy_cpu;
  wire [3:0] current_phy_mode_cpu = timed_mode_valid_cpu ? timed_mode_cpu : snapshot_cpu[23:20];
  function [3:0] timed_phy_mode(input [1:0] target);
    timed_phy_mode = target[0] ? {3'b110, target[1]} : 4'd11;
  endfunction
  wire ft2_commit_cpu = ft2_enable_ack_cpu && ack_word_cpu[7:0] == OK;
  assign rx_ft2_lid_cpu   = ft2_commit_cpu ? mb_phy_link_cpu[23:0] : ft2_committed_lid_cpu;
  assign rx_ft1_a2_16_cpu = FT1_A2_16 && current_phy_mode_cpu == 4'd11;
  assign rx_ft2_link_cpu  = FT2_ACTIVE && current_phy_mode_cpu[3:2] == 2'b11;
  wire [2:0] fast_mode_cpu = MULTIRATE ? current_phy_mode_cpu[2:0] : 0;
  assign rx_link_rate_cpu = rx_ft2_link_cpu ?
      (ft2_commit_cpu ? mb_ft2_rate_cpu : ft2_committed_rate_cpu) :
      MULTIRATE_LINK && (current_phy_mode_cpu[3] || fast_mode_cpu == 3) ? fast_mode_cpu[1:0] : 0;
  wire fast_read_cpu = MULTIRATE_RX && (current_phy_mode_cpu == 1 || current_phy_mode_cpu == 2);
  assign rx_fast_exclusive_cpu = fast_read_cpu ||
      (MULTIRATE && busy_cpu && mb_command_cpu == PHY_ENABLE && |mb_phy_link_cpu[28:26]);
  // Only selected header fields cross as a held bundle. Payload ownership passes
  // through the same request/ACK handshake, in a simple dual-clock RAM.
  reg [767:0] phy_snapshot_src, phy_snapshot_cpu;
  wire phy_ram_we_src, snapshot_scrub, snapshot_destroyed;
  (* ASYNC_REG = "TRUE" *) reg [1:0] snapshot_scrub_cpu;
  wire [23:0] phy_input_last_low;
  wire queue_lmac_quiet;
  wire source_anchor_load;
  wire [63:0] queue_live_epoch = rx_epoch_src;
  // Compare the complete epoch on the admission edge. Independent chunks
  // keep a single 64-bit carry chain out of the secure owner handshake.
  (* keep = "true" *) wire [3:0] security_epoch_match;
  for (genvar part = 0; part < 4; part = part + 1) begin : check_epoch
    assign security_epoch_match[part] =
        rx_lmac_security_src[624+16*part+:16] == queue_live_epoch[16*part+:16];
  end
  wire source_secure = rx_lmac_security_src[720];
  wire source_destroy = rx_lmac_destroy_src;
  wire queue_host_drained_src, queue_host_transport_idle;
  wire queue_reserve_request, queue_reserve_ready;
  wire [1:0] queue_retire;
  assign rx_credit_token_queue = rx_credit_token_src;
  assign rx_freeze_queue = rx_freeze_src;
  assign rx_freeze_keep_window_queue = rx_freeze_keep_window_src;

  wire [ 8:0] phy_ram_waddr_src;
  wire [31:0] phy_ram_rdata_cpu;
  reg  [31:0] phy_read_mask_cpu;
  reg window_ready_cpu, window_publish_cpu, read_pending_cpu, window_read_cpu;
  reg slot_token_cpu, slot_complete_cpu;
  assign rx_slot_data_cpu = (RETAINED_IO_ONLY && !RX_RETAIN_SLOTS) ? 32'd0 : phy_ram_rdata_cpu;
  // The slot response consumes 32 sample bits and 12 segment bits. Passive
  // PHY_READ publishes both full 64-bit identities through the header RAM.
  localparam [767:0] SLOT_FIELDS =
      (768'h3 << 36) | (768'hffffffff << 192) | (768'hfff << 256) |
      (768'h7ff << 320) | (768'hfffff << 352);
  assign rx_slot_snapshot_cpu = phy_snapshot_cpu;
  wire window_ar_cpu = (legacy_ar_cpu || (fast_read_cpu && s_axi_arvalid && s_axi_arready)) && s_axi_araddr >= 12'h100 && s_axi_araddr < 12'h960;
  wire [31:0] payload_mask_cpu, legacy_rdata_cpu;
  wire phy_ram_re_cpu, legacy_error_cpu;
  localparam READ_IMMEDIATE = 1'b0, READ_PAYLOAD = 1'b1;
  wire legacy_read_kind_cpu;
  generate
    if (RETAINED_IO_ONLY && !MULTIRATE_RX) begin : no_legacy_window
      assign payload_mask_cpu = 0;
      assign phy_ram_re_cpu = 0;
      assign legacy_read_kind_cpu = READ_IMMEDIATE;
      assign legacy_rdata_cpu = 0;
      assign legacy_error_cpu = 1;
    end else begin : legacy_window
      wire [31:0] payload_length_cpu = phy_snapshot_cpu[320+:32];
      // Byte k of word W (offset 4W) is valid iff 4W+k<length, i.e. W<length/4,
      // or W==length/4 and k<length%4. Bounds are registered from the CPU-local
      // header one edge after capture; window_ready rises on that same edge and
      // PHY_READ clears it first, so no AR uses a stale bound. AR then compares
      // only the 10-bit word address instead of four 32-bit sums.
      reg  [ 9:0] payload_end_word_cpu;
      reg  [31:0] payload_tail_mask_cpu;
      always @(posedge s_axi_aclk)
        if (!cpu_resetn) begin
          payload_end_word_cpu  <= 0;
          payload_tail_mask_cpu <= 0;
        end else begin
          payload_end_word_cpu <= (payload_length_cpu[31:2] >= 30'd512 ? 10'd512 :
                                         payload_length_cpu[11:2]) + 10'h058;
          payload_tail_mask_cpu <= {
            {8{payload_length_cpu[1:0] > 2'd3}},
            {8{payload_length_cpu[1:0] > 2'd2}},
            {8{payload_length_cpu[1:0] > 2'd1}},
            {8{payload_length_cpu[1:0] > 2'd0}}
          };
        end
      // Meaningful only for araddr>=0x160, where araddr[11:2]=0x58+W.
      assign payload_mask_cpu = s_axi_araddr[11:2] < payload_end_word_cpu ? 32'hffffffff :
            s_axi_araddr[11:2] == payload_end_word_cpu ? payload_tail_mask_cpu : 32'd0;
      assign phy_ram_re_cpu = window_ar_cpu && window_ready_cpu && s_axi_araddr >= 12'h160 &&
            s_axi_araddr[1:0] == 0 && (|payload_mask_cpu);

      reg [31:0] data;
      reg error;
      reg kind;
      assign legacy_read_kind_cpu = kind;
      assign legacy_rdata_cpu = data;
      assign legacy_error_cpu = error;
      always @* begin
        data  = 0;
        error = 0;
        kind  = READ_IMMEDIATE;
        if (window_ar_cpu && health_fault_cpu && s_axi_araddr[1:0] == 0) data = 0;
        else if (window_ar_cpu && s_axi_araddr[1:0] == 0 && window_ready_cpu) begin
          if (s_axi_araddr < 12'h160)
            data = RETAINED_IO_ONLY ? transport_snapshot_data : phy_snapshot_cpu[((s_axi_araddr-12'h100)>>2)*32+:32];
          else if (phy_ram_re_cpu) kind = READ_PAYLOAD;
        end else error = 1;
      end
    end
  endgenerate
  wire phy_backpressure_fault_src;
  // Independent CPU-domain health monitor. A held request cannot alias like
  // sampling a freely running toggle. Only one probe is outstanding.
  localparam [10:0] HEALTH_LIMIT = 11'd1024;
  reg  source_clock_timeout_cpu;
  wire clock_timeout_cpu = source_clock_timeout_cpu;
  reg health_armed_cpu, probe_req_cpu, probe_pending_cpu;
  reg [9:0] probe_age_cpu;
  reg probe_ack_src, source_fault_sticky_src;
  wire cadence_fault_src, anchor_timeout_src;
  reg  probe_echo_cpu;
  wire source_fault;
  (* ASYNC_REG="TRUE" *) reg [1:0] probe_req_sync_src, probe_ack_sync_cpu;
  (* ASYNC_REG="TRUE" *) reg [1:0] clock_fault_sync_src;
  (* ASYNC_REG="TRUE" *) reg [1:0] cadence_sync_cpu, anchor_sync_cpu, fault_sync_cpu;
  wire [31:0] health_word = {
    24'd0,
    fault_sync_cpu[1],
    2'b0,
    anchor_sync_cpu[1],
    cadence_sync_cpu[1],
    clock_timeout_cpu,
    probe_pending_cpu,
    health_armed_cpu
  };
  assign io_resetn_src = source_resetn;
  assign io_clock_fault_cpu = clock_timeout_cpu;
  assign health_fault_cpu = |(health_word & 32'h0000009c);
  always @(posedge s_axi_aclk) begin
    if (!cpu_resetn) begin
      probe_req_cpu <= 0;
      probe_pending_cpu <= 0;
      probe_age_cpu <= 0;
      source_clock_timeout_cpu <= 0;
      probe_echo_cpu <= 0;
      probe_ack_sync_cpu <= 0;
      cadence_sync_cpu <= 0;
      anchor_sync_cpu <= 0;
      fault_sync_cpu <= 0;
    end else begin
      probe_ack_sync_cpu <= {probe_ack_sync_cpu[0], probe_ack_src};
      cadence_sync_cpu <= {cadence_sync_cpu[0], cadence_fault_src};
      anchor_sync_cpu <= {anchor_sync_cpu[0], anchor_timeout_src};
      fault_sync_cpu <= {fault_sync_cpu[0], source_fault_sticky_src};
      probe_echo_cpu <= probe_ack_sync_cpu[1];
      if (!health_armed_cpu) begin
        probe_pending_cpu <= 0;
        probe_age_cpu <= 0;
      end else if (!probe_pending_cpu) begin
        // Reuse no stale ACK: wait for the old request to be reflected first.
        if (probe_echo_cpu == probe_req_cpu) begin
          probe_req_cpu <= ~probe_req_cpu;
          probe_pending_cpu <= 1;
          probe_age_cpu <= 0;
        end else if (probe_age_cpu == HEALTH_LIMIT - 1) source_clock_timeout_cpu <= 1;
        else probe_age_cpu <= probe_age_cpu + 1'b1;
      end else if (probe_age_cpu == HEALTH_LIMIT - 1) source_clock_timeout_cpu <= 1;
      else if (probe_echo_cpu == probe_req_cpu) begin
        probe_pending_cpu <= 0;
        probe_age_cpu <= 0;
      end else probe_age_cpu <= probe_age_cpu + 1'b1;
    end
  end
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      probe_req_sync_src <= 0;
      probe_ack_src <= 0;
      clock_fault_sync_src <= 0;
    end else begin
      probe_req_sync_src <= {probe_req_sync_src[0], probe_req_cpu};
      probe_ack_src <= probe_req_sync_src[1];
      clock_fault_sync_src <= {clock_fault_sync_src[0], clock_timeout_cpu};
    end
  end
  reg aw_hold_cpu, w_hold_cpu;
  reg [11:0] awaddr_cpu;
  reg [31:0] wdata_cpu;
  reg [3:0] wstrb_cpu;
  wire slot_busy_cpu = RX_RETAIN_SLOTS && busy_cpu && mb_command_cpu == SLOT_COMMAND;
  wire ps_busy_cpu = busy_cpu && !slot_busy_cpu;
  assign s_axi_awready = cpu_resetn && !aw_hold_cpu && !s_axi_bvalid;
  assign s_axi_wready = cpu_resetn && !w_hold_cpu && !s_axi_bvalid;
  assign s_axi_arready = cpu_resetn && !s_axi_rvalid && !read_pending_cpu &&
      !(RETAINED_IO_ONLY &&
        ((ps_busy_cpu && transport_status_read) || (busy_cpu && transport_header_read)));
  assign owner_epoch_cpu = snapshot_cpu[127:64];
  // Ordinary frame reads/snapshots may overlap TX. Only ownership-changing
  // commands revoke this seam while pending; otherwise PHY_READ busy would
  // spuriously cancel an unrelated transmission. Health remains live.
  assign owner_epoch_valid_cpu = cpu_resetn && health_armed_cpu &&
        ((health_word & 32'h0000009c) == 0) && owner_ok_snapshot_cpu &&
        !(busy_cpu && mb_owner_cmd_cpu);
  always @(posedge s_axi_aclk) begin
    if (!cpu_resetn) begin
      epoch_shadow_cpu <= 0;
      flags_shadow_cpu <= 0;
      mb_epoch_cpu <= 0;
      mb_flags_cpu <= 0;
      phy_arg_shadow_cpu <= 0;
      mb_phy_arg_cpu <= 0;
      phy_snapshot_cpu <= 0;
      phy_link_shadow_cpu <= 0;
      mb_phy_link_cpu <= 0;
      phy_init_shadow_cpu <= 0;
      mb_phy_init_cpu <= 0;
      mb_command_cpu <= 0;
      mb_seq_cpu <= 0;
      req_toggle_cpu <= 0;
      busy_cpu <= 0;
      hc_irq_done <= 0;
      hc_irq_mask <= 0;
      mb_owner_cmd_cpu <= 0;
      owner_ok_snapshot_cpu <= 0;
      ack_sync_cpu <= 0;
      ack_seen_cpu <= 0;
      ack_capture_cpu <= 0;
      ft2_enable_ack_cpu <= 0;
      ft2_disable_ack_cpu <= 0;
      ft2_committed_lid_cpu <= 0;
      connected_lid_cpu <= 0;
      timed_mode_valid_cpu <= 0;
      timed_mode_cpu <= 0;
      phy_command_ack_cpu <= 0;
      timed_profile_legal_cpu <= 0;
      ft2_committed_rate_cpu <= 1;
      snapshot_cpu <= 0;
      transport_snapshot_valid_cpu <= 0;
      ack_word_cpu <= 0;
      slot_ack_word_cpu <= 0;
      health_armed_cpu <= 0;
      aw_hold_cpu <= 0;
      w_hold_cpu <= 0;
      awaddr_cpu <= 0;
      wdata_cpu <= 0;
      wstrb_cpu <= 0;
      s_axi_bvalid <= 0;
      s_axi_bresp <= 0;
      s_axi_rvalid <= 0;
      s_axi_rresp <= 0;
      s_axi_rdata <= 0;
      window_ready_cpu <= 0;
      window_publish_cpu <= 0;
      read_pending_cpu <= 0;
      window_read_cpu <= 0;
      phy_read_mask_cpu <= 0;
      slot_token_cpu <= 0;
      slot_complete_cpu <= 0;
      rx_slot_ack_cpu <= 0;
      rx_slot_code_cpu <= 0;
    end else begin
      // One edge AFTER header/result capture, consume only CPU-local registers.
      // No new result_src CDC consumer or exception is introduced.
      ft2_enable_ack_cpu <= ack_capture_cpu && mb_ft2_cpu &&
                            (mb_command_cpu == PHY_ENABLE || mb_command_cpu == PHY_RECONFIG);
      ft2_disable_ack_cpu <= FT2_ACTIVE && ack_capture_cpu && mb_command_cpu == PHY_RECONFIG &&
                             !mb_ft2_cpu;
      if (ft2_commit_cpu) begin
        ft2_committed_lid_cpu  <= mb_phy_link_cpu[23:0];
        ft2_committed_rate_cpu <= mb_ft2_rate_cpu;
      end else if (ft2_disable_ack_cpu && ack_word_cpu[7:0] == OK) begin
        ft2_committed_lid_cpu  <= 0;
        ft2_committed_rate_cpu <= 0;
      end
      phy_command_ack_cpu <= FT2_ACTIVE && ack_capture_cpu &&
          (mb_command_cpu == PHY_ENABLE || mb_command_cpu == PHY_RECONFIG ||
           mb_command_cpu == STOP || mb_command_cpu == FLUSH || mb_command_cpu == INIT);
      if (phy_command_ack_cpu && ack_word_cpu[7:0] == OK) begin
        timed_mode_valid_cpu <= 0;
        timed_profile_legal_cpu <= 0;
        if (mb_command_cpu == PHY_ENABLE || mb_command_cpu == PHY_RECONFIG) begin
          connected_lid_cpu <= mb_phy_link_cpu[23:0];
          timed_profile_legal_cpu <= mb_ft1_a2_16_cpu ||
              (mb_ft2_cpu && mb_phy_link_cpu[31:30] == 2'd2 && !mb_phy_arg_cpu[7]);
        end
      end
      if (FT2_ACTIVE && rx_timed_change_cpu) begin
        timed_mode_valid_cpu <= 1;
        timed_mode_cpu <= timed_phy_mode(rx_timed_target_cpu);
        ft2_committed_rate_cpu <= rx_timed_target_cpu[0] ? 2'd2 : 2'd0;
        ft2_committed_lid_cpu <= rx_timed_target_cpu[0] ? connected_lid_cpu : 24'd0;
      end
      slot_complete_cpu <= 0;
      if (slot_complete_cpu) begin
        rx_slot_ack_cpu  <= slot_token_cpu;
        rx_slot_code_cpu <= slot_ack_word_cpu;
      end
      // Reuse the existing source-registered mailbox and its bounded CDC.
      // AXI write assembly wins arbitration; a held toggle waits, never drops.
      if (RX_RETAIN_SLOTS &&
                rx_slot_request_cpu != slot_token_cpu &&
                !busy_cpu && !slot_complete_cpu && !aw_hold_cpu && !w_hold_cpu &&
                !s_axi_awvalid && !s_axi_wvalid && !s_axi_bvalid &&
                !window_read_cpu && !window_ar_cpu && !rx_slot_read_cpu) begin
        slot_token_cpu <= rx_slot_request_cpu;
        mb_command_cpu <= SLOT_COMMAND;
        mb_owner_cmd_cpu <= 0;
        mb_phy_arg_cpu <= {28'd0, rx_slot_index_cpu, rx_slot_op_cpu};
        mb_phy_init_cpu <= rx_slot_generation_cpu;
        busy_cpu <= 1;
        req_toggle_cpu <= ~req_toggle_cpu;
        if (rx_slot_op_cpu == 0) window_ready_cpu <= 0;
      end
      if (snapshot_scrub_cpu[1]) window_ready_cpu <= 0;
      window_publish_cpu <= 0;
      if (window_publish_cpu) window_ready_cpu <= ack_word_cpu[7:0] == OK;
      if ((health_word & 32'h0000009c) != 0) window_ready_cpu <= 0;
      ack_sync_cpu <= {ack_sync_cpu[0], ack_toggle_src};
      // Source response bundle was captured one l_clk BEFORE ack_toggle_src.
      // Add another CPU edge after synchronizer recognition before capturing.
      if (ack_sync_cpu[1] != ack_seen_cpu && !ack_capture_cpu) ack_capture_cpu <= 1;
      if (ack_capture_cpu) begin
        if (RX_RETAIN_SLOTS && mb_command_cpu == SLOT_COMMAND) begin
          slot_complete_cpu <= 1;
          // SOURCE_FAULT (4) must not truncate to a successful slot ACK.
          slot_ack_word_cpu <= result_src == SOURCE_FAULT ? 2'd2 : result_src[1:0];
        end else begin
          transport_snapshot_valid_cpu <= RETAINED_IO_ONLY;
          snapshot_cpu <= RETAINED_IO_ONLY ? {480'd0, snapshot_src[127:64], 32'd0, snapshot_src[31:0]} : snapshot_src;
          owner_ok_snapshot_cpu <= owner_ok_snapshot_src;
          if (mb_command_cpu == FLUSH && result_src == OK) health_armed_cpu <= 0;
          ack_word_cpu <= {mb_seq_cpu, result_src};
        end
        if (((!RETAINED_IO_ONLY || fast_read_cpu) && mb_command_cpu == PHY_READ) ||
                    (RX_RETAIN_SLOTS && mb_command_cpu == SLOT_COMMAND && mb_phy_arg_cpu[2:0] == 0)) begin
          phy_snapshot_cpu   <= RETAINED_IO_ONLY ? (phy_snapshot_src & SLOT_FIELDS) : phy_snapshot_src;
          window_publish_cpu <= !RETAINED_IO_ONLY || mb_command_cpu == PHY_READ;
        end
        ack_seen_cpu <= ack_sync_cpu[1];
        ack_capture_cpu <= 0;
        busy_cpu <= 0;
      end
      if (s_axi_awvalid && s_axi_awready) begin
        aw_hold_cpu <= 1;
        awaddr_cpu  <= s_axi_awaddr;
      end
      if (s_axi_wvalid && s_axi_wready) begin
        w_hold_cpu <= 1;
        wdata_cpu  <= s_axi_wdata;
        wstrb_cpu  <= s_axi_wstrb;
      end
      if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 0;
      if (aw_hold_cpu && w_hold_cpu && !s_axi_bvalid &&
          (!slot_busy_cpu || awaddr_cpu == HC_IRQ_MASK || awaddr_cpu == HC_IRQ_CLEAR)) begin
        aw_hold_cpu  <= 0;
        w_hold_cpu   <= 0;
        s_axi_bvalid <= 1;
        s_axi_bresp  <= 0;
        if (wstrb_cpu != 4'hf || awaddr_cpu[1:0] != 0 || (RETAINED_IO_ONLY && awaddr_cpu[11:8] != 0))
          s_axi_bresp <= 2'b10;
        else if (awaddr_cpu == HC_IRQ_MASK) hc_irq_mask <= wdata_cpu[0];
        else if (awaddr_cpu == HC_IRQ_CLEAR) begin
          if (wdata_cpu[0]) hc_irq_done <= 0;
        end else if (ps_busy_cpu) s_axi_bresp <= 2'b10;
        else
          case (awaddr_cpu)
            12'h078: begin
              if (|wdata_cpu[31:8] || (wdata_cpu[7] && !FT2_ACTIVE)) s_axi_bresp <= 2'b10;
              else phy_arg_shadow_cpu <= wdata_cpu;
            end
            12'h07c: begin
              if (!legal_phy_write) s_axi_bresp <= 2'b10;
              else phy_link_shadow_cpu <= wdata_cpu;
            end
            12'h080: phy_init_shadow_cpu <= wdata_cpu;
            12'h014: epoch_shadow_cpu[31:0] <= wdata_cpu;
            12'h018: epoch_shadow_cpu[63:32] <= wdata_cpu;
            12'h01c: begin
              if (wdata_cpu[31:1] != 0) s_axi_bresp <= 2'b10;
              else flags_shadow_cpu <= wdata_cpu[0];
            end
            12'h010: begin
              // Exact completed retry only. Same sequence with altered arguments
              // cannot masquerade as an ACK for a new operation.
              if (((RETAINED_IO_ONLY || RX_RETAIN_SLOTS) && !fast_read_cpu && wdata_cpu[7:0] == PHY_READ) ||
                  (MULTIRATE && wdata_cpu[7:0] == PHY_ENABLE &&
                   |phy_link_shadow_cpu[28:26] && !rx_fast_permit_cpu) ||
                  (wdata_cpu[7:0] == PHY_RECONFIG && !rx_reconfig_permit_cpu) ||
                                wdata_cpu[31:8] == 0 || wdata_cpu[7:0] < INIT || wdata_cpu[7:0] == 8'd4 ||
                                (wdata_cpu[7:0] > PHY_READ &&
                                 !(PHY_RECONFIG_CAPABLE && wdata_cpu[7:0] == PHY_RECONFIG)))
                s_axi_bresp <= 2'b10;
              else if (wdata_cpu[31:8] == mb_seq_cpu) begin
                if (wdata_cpu[7:0] != mb_command_cpu || epoch_shadow_cpu !=
                                    mb_epoch_cpu || flags_shadow_cpu != mb_flags_cpu ||
                                    phy_arg_shadow_cpu != mb_phy_arg_cpu || phy_link_shadow_cpu !=
                                    mb_phy_link_cpu || phy_init_shadow_cpu != mb_phy_init_cpu)
                  s_axi_bresp <= 2'b10;
              end else if (wdata_cpu[31:8] < mb_seq_cpu) s_axi_bresp <= 2'b10;
              else if ((wdata_cpu[7:0] == PHY_READ || wdata_cpu[7:0] == PHY_RECONFIG ||
                                      wdata_cpu[7:0] == INIT ||
                                      wdata_cpu[7:0] == STOP || wdata_cpu[7:0] == FLUSH) &&
                                     (window_read_cpu || window_ar_cpu))
                s_axi_bresp <= 2'b10;  // old window read wins, including its R handshake edge
              else begin
                mb_command_cpu <= wdata_cpu[7:0];
                mb_seq_cpu <= wdata_cpu[31:8];
                mb_owner_cmd_cpu <= wdata_cpu[7:0] == INIT ||
                                    wdata_cpu[7:0] == STOP || wdata_cpu[7:0] == FLUSH;
                mb_epoch_cpu <= epoch_shadow_cpu;
                mb_flags_cpu <= flags_shadow_cpu;
                mb_phy_arg_cpu <= phy_arg_shadow_cpu;
                mb_phy_link_cpu <= phy_link_shadow_cpu;
                mb_phy_init_cpu <= phy_init_shadow_cpu;
                busy_cpu <= 1;
                hc_irq_done <= 0;
                req_toggle_cpu <= ~req_toggle_cpu;
                if (wdata_cpu[7:0] == PHY_READ || wdata_cpu[7:0] == INIT ||
                                    wdata_cpu[7:0] == STOP || wdata_cpu[7:0] == FLUSH)
                  window_ready_cpu <= 0;
                if (wdata_cpu[7:0] == INIT) health_armed_cpu <= 1;
              end
            end
            default: s_axi_bresp <= 2'b10;
          endcase
      end
      if (ack_capture_cpu && busy_cpu && mb_command_cpu != SLOT_COMMAND) hc_irq_done <= 1;
      if (s_axi_rvalid && s_axi_rready) begin
        s_axi_rvalid <= 0;
        window_read_cpu <= 0;
      end
      if (read_pending_cpu) begin
        read_pending_cpu <= 0;
        s_axi_rvalid <= 1;
        s_axi_rresp <= 0;
        s_axi_rdata <= health_fault_cpu ? 32'd0 : (phy_ram_rdata_cpu & phy_read_mask_cpu);
      end
      if (s_axi_arvalid && s_axi_arready) begin
        s_axi_rvalid <= 1;
        s_axi_rresp <= 0;
        window_read_cpu <= window_ar_cpu;
        if (RETAINED_IO_ONLY && transport_status_read && s_axi_araddr[1:0] == 0)
          s_axi_rdata <= transport_snapshot_valid_cpu ? transport_snapshot_data : 0;
        else
          case (s_axi_araddr)
            12'h000: s_axi_rdata <= 32'h48304331;
            12'h004: s_axi_rdata <= 32'h0001000c;
            12'h008: s_axi_rdata <= capabilities_cpu;
            12'h00c: s_axi_rdata <= ack_word_cpu;
            12'h014: s_axi_rdata <= epoch_shadow_cpu[31:0];
            12'h018: s_axi_rdata <= epoch_shadow_cpu[63:32];
            12'h01c: s_axi_rdata <= {31'd0, flags_shadow_cpu};
            12'h020: s_axi_rdata <= snapshot_cpu[31:0];
            12'h024: s_axi_rdata <= snapshot_cpu[63:32];
            12'h028: s_axi_rdata <= snapshot_cpu[95:64];
            12'h02c: s_axi_rdata <= snapshot_cpu[127:96];
            12'h030: s_axi_rdata <= snapshot_cpu[159:128];
            12'h034: s_axi_rdata <= snapshot_cpu[191:160];
            12'h038: s_axi_rdata <= snapshot_cpu[223:192];
            12'h03c: s_axi_rdata <= snapshot_cpu[255:224];
            12'h040: s_axi_rdata <= snapshot_cpu[287:256];
            12'h044: s_axi_rdata <= snapshot_cpu[319:288];
            12'h048: s_axi_rdata <= snapshot_cpu[351:320];
            12'h04c: s_axi_rdata <= snapshot_cpu[383:352];
            12'h050: s_axi_rdata <= snapshot_cpu[415:384];
            12'h054: s_axi_rdata <= snapshot_cpu[447:416];
            12'h058: s_axi_rdata <= snapshot_cpu[479:448];
            12'h05c: s_axi_rdata <= snapshot_cpu[511:480];
            12'h060: s_axi_rdata <= snapshot_cpu[543:512];
            12'h064: s_axi_rdata <= snapshot_cpu[575:544];
            12'h068: s_axi_rdata <= snapshot_cpu[607:576];
            12'h06c: s_axi_rdata <= health_word;
            12'h070: s_axi_rdata <= 32'd1024;
            12'h078: s_axi_rdata <= phy_arg_shadow_cpu;
            12'h07c: s_axi_rdata <= phy_link_shadow_cpu;
            12'h080: s_axi_rdata <= phy_init_shadow_cpu;
            HC_IRQ_STATUS, HC_IRQ_CLEAR: s_axi_rdata <= {31'd0, hc_irq_done};
            HC_IRQ_MASK: s_axi_rdata <= {31'd0, hc_irq_mask};
            default: begin
              if (legacy_read_kind_cpu == READ_IMMEDIATE) begin
                s_axi_rdata <= legacy_rdata_cpu;
                s_axi_rresp <= {legacy_error_cpu, 1'b0};
              end else begin
                s_axi_rvalid <= 0;
                read_pending_cpu <= 1;
                phy_read_mask_cpu <= payload_mask_cpu;
              end
            end
          endcase
      end
    end
  end

  localparam IDLE = 4'd0,
        EXEC = 4'd1, HOLD_INIT = 4'd2, RELEASE_INIT = 4'd3, LOAD_INIT = 4'd4, CHECK_INIT = 4'd5,
        HOLD_STOP = 4'd6, HOLD_FLUSH = 4'd7, WAIT_FLUSH = 4'd8, DONE = 4'd9, ACK = 4'd10,
        WAIT_ANCHOR = 5'd11, PHY_WAIT = 5'd12, PHY_COPY = 5'd13, PHY_POP = 5'd14, PHY_SEAL = 5'd15,
        SLOT_ISSUE = 5'd16, SLOT_WAIT = 5'd17, SLOT_ERASE = 5'd18, TRANSPORT_HEADER = 5'd19, TRANSPORT_STATUS = 5'd20;
  reg [4:0] state_src;
  reg [3:0] timer_src;
  reg req_seen_src;
  reg [7:0] cmd_command_src;
  reg [63:0] cmd_epoch_src;
  reg cmd_flags_src;
  reg [31:0] cmd_phy_arg_src, cmd_phy_link_src, cmd_phy_init_src;
  reg phy_connect_src, phy_crc32_src;
  reg phy_enabled_src, phy_cfg_src, timed_cfg_src;
  reg [3:0] phy_mode_src;
  assign rx_ft2_link_src   = FT2_ACTIVE && phy_enabled_src && phy_mode_src[3:2] == 2'b11;
  assign rx_ft2_pilot4_src = rx_ft2_link_src && phy_mode_src[0];
  wire ft1_1m_16_src = MULTIRATE_LINK && (phy_mode_src == 4'd3 || phy_mode_src == 4'd11);
  wire fast_rx_src = MULTIRATE_RX && (phy_mode_src == 1 || phy_mode_src == 2);
  reg [23:0] phy_lid_src;
  reg [31:0] phy_init_src;
  reg [23:0] cmd_seq_src;
  reg pack_hold_src, aligned_src;
  reg flush_req_src;
  assign rx_link_rate_src = rx_ft2_link_src ? ft2_rate_src : MULTIRATE_LINK && phy_enabled_src && (phy_mode_src[3] || ft1_1m_16_src) ? phy_mode_src[1:0] : 0;
  wire phy_event_cfg_src = TX_LMAC && rx_reserve_request_src;
  wire phy_configure_src = phy_cfg_src || phy_event_cfg_src;
  wire reconfig_src = cmd_command_src == PHY_RECONFIG;
  wire bad_phy_request_src;
  wire [1:0] cmd_ft2_rate_src;
  wire [3:0] cmd_phy_mode_src;
  reg [6:0] phy_seed_src;
  reg ft2_rx_no_pilot_src;
  wire phy_ready_src;
  assign rx_timed_legal_src = FT2_ACTIVE && phy_ready_src && rx_now_valid_src &&
      phy_connect_src && !phy_crc32_src && !ft2_rx_no_pilot_src &&
      (phy_mode_src == 4'd11 || (rx_ft2_link_src && ft2_rate_src == 2'd2));
  wire [3:0] timed_mode_src = timed_phy_mode(rx_timed_target_src);
  assign rx_timed_ready_src = FT2_ACTIVE && phy_ready_src && rx_now_valid_src && !phy_cfg_src &&
      phy_mode_src == timed_mode_src && rx_link_rate_src == (rx_timed_target_src[0] ? 2'd2 : 2'd3);
  reg [10:0] phy_copy_addr_src, phy_copy_length_src;
  wire phy_copy_last_src = ({1'b0, phy_copy_addr_src} + 12'd1) == {1'b0, phy_copy_length_src};
  reg phy_cfg_rejected_src;
  wire epoch_load_src;
  wire source_anchored;
  wire [63:0] source_base;
  wire source_flush_ack, epoch_fault, source_epoch_valid;
  wire [7:0] source_fault_reason;
  wire [63:0] source_epoch, source_samples;
  wire epoch_matches = cmd_epoch_src == source_epoch;
  // Both operands are unsigned, so this also rejects a zero epoch.
  wire epoch_newer = cmd_epoch_src > source_epoch;

  wire profile_ok, profile_live, alignment_ok, input_error, health_fault_src;
  wire observation_pair, observation_full_src, sample_valid, pair_valid_src;
  wire [5:0] observation_flags_src, anchor_age_src;
  wire [63:0] observation_pairs_next, observation_clocks_src, source_now_src;
  // The absolute counter is the shared epoch base and mailbox time source.
  reg [63:0] observation_pairs_src;
  always @(posedge l_clk) observation_pairs_src <= observation_pairs_next;
  assign source_fault = epoch_fault || health_fault_src || phy_backpressure_fault_src;
  always @(posedge l_clk)
    if (!source_resetn) source_fault_sticky_src <= 0;
    else if (source_fault) source_fault_sticky_src <= 1;

  sle_pl_io_rx_profile_check #(
      .MULTIRATE_RX(MULTIRATE_RX),
      .MULTIRATE_LINK(MULTIRATE_LINK),
      .FT1_A2_16(FT1_A2_16),
      .FT2_ACTIVE(FT2_ACTIVE),
      .HC_IRQ_CAPABLE(HC_IRQ_CAPABLE)
  ) i_profile_check (
      // AXI-local capability and write checks
      .ps_busy_cpu(ps_busy_cpu),
      .rx_fast_permit_cpu(rx_fast_permit_cpu),
      .wdata_cpu(wdata_cpu),
      .mb_phy_link_cpu(mb_phy_link_cpu),
      .capabilities_cpu(capabilities_cpu),
      .legal_phy_write(legal_phy_write),
      .mb_ft2_cpu(mb_ft2_cpu),
      .mb_ft1_a2_16_cpu(mb_ft1_a2_16_cpu),
      .mb_ft2_rate_cpu(mb_ft2_rate_cpu),
      // Source-local PHY_ENABLE and PHY_RECONFIG checks
      .cmd_phy_arg_src(cmd_phy_arg_src),
      .cmd_phy_link_src(cmd_phy_link_src),
      .cmd_phy_init_src(cmd_phy_init_src),
      .phy_enabled_src(phy_enabled_src),
      .reconfig_src(reconfig_src),
      .cmd_flags_src(cmd_flags_src),
      .epoch_matches(epoch_matches),
      .source_anchored(source_anchored),
      .rx_context_drained_source(rx_context_drained_source),
      .snapshot_scrub(snapshot_scrub),
      .source_destroy(source_destroy),
      .bad_phy_request_src(bad_phy_request_src),
      .cmd_phy_mode_src(cmd_phy_mode_src),
      .cmd_ft2_rate_src(cmd_ft2_rate_src),
      // Fixed-profile sample admission and diagnostics
      .l_clk(l_clk),
      .source_resetn(source_resetn),
      .raw_adc_reset(raw_adc_reset),
      .fir_active(fir_active),
      .valid_i(valid_i),
      .valid_q(valid_q),
      .actual_enable_mask(actual_enable_mask),
      .waiting_anchor(state_src == WAIT_ANCHOR),
      .aligned_src(aligned_src),
      .pack_hold_src(pack_hold_src),
      .flush_req_src(flush_req_src),
      .source_epoch_valid(source_epoch_valid),
      .source_fault(source_fault),
      .clock_fault_src(clock_fault_sync_src[1]),
      .source_anchor_load(source_anchor_load),
      .observation_pairs_src(observation_pairs_src),
      .observation_pairs_next(observation_pairs_next),
      .observation_clocks_src(observation_clocks_src),
      .source_now_src(source_now_src),
      .observation_flags_src(observation_flags_src),
      .anchor_age_src(anchor_age_src),
      .pair_valid_src(pair_valid_src),
      .observation_full_src(observation_full_src),
      .cadence_fault_src(cadence_fault_src),
      .anchor_timeout_src(anchor_timeout_src),
      .observation_pair(observation_pair),
      .profile_ok(profile_ok),
      .profile_live(profile_live),
      .alignment_ok(alignment_ok),
      .input_error(input_error),
      .health_fault_src(health_fault_src),
      .sample_valid(sample_valid),
      .epoch_load_src(epoch_load_src)
  );

  wire phy_frame_valid_src;
  wire [10:0] phy_frame_length_src;
  wire [7:0] phy_read_data_src;
  wire phy_cfg_busy_src, phy_cfg_reject_src, phy_frame_connect_src, phy_frame_crc32_src;
  wire [31:0] phy_crc32_fail_src, phy_unsupported_src, phy_duplicates_src;
  wire [19:0] phy_frame_info_src;
  wire [63:0] phy_frame_sample_src, phy_frame_segment_src;
  wire [1:0] phy_frame_phase_src;
  wire [31:0] phy_crc12_src, phy_crc24_src, phy_overflow_src, phy_gap_src;

  // Parser timing and the retained queue share l_clk. An offer remains
  // pinned until the queue consumes the frame or a passive read pops it.
  wire phy_input_valid_src, phy_input_consume_src;
  wire [63:0] phy_input_sample_src;
  wire [ 7:0] phy_input_rd_data_src;
  wire queue_consume, retained_valid, retained_connect, retained_crc32;
  wire [10:0] queue_rd_addr, retained_length;
  wire [19:0] retained_info;
  wire [63:0] retained_sample, retained_segment;
  wire [1:0] retained_phase;
  wire [7:0] retained_data;
  wire queue_offer, offer_idle, queue_connect, queue_crc32;
  wire [10:0] queue_length;
  wire [19:0] queue_info;
  wire [63:0] queue_sample, queue_segment;
  wire [23:0] queue_last_low;
  wire queue_local_drained;
  wire phy_cancel_src = !phy_enabled_src || source_fault || pack_hold_src ||
        !source_epoch_valid || !profile_live || raw_adc_reset;
  wire ft2_frame_done, ft2_body_fail, ft2_truncated;
  wire [19:0] ft2_info;
  wire [63:0] ft2_anchor, ft2_terminal;
  wire [3:0] ev_header_ok_raw, ev_body_ok_raw, ev_body_fail_raw, ev_truncated_raw;
  wire [255:0] ev_last_raw;
  wire parser_groups_drained_src;
  wire phy_live_src;

  sle_pl_io_rx_phy_datapath #(
      .MULTIRATE(MULTIRATE),
      .FT2_ACTIVE(FT2_ACTIVE),
      .TX_LMAC(TX_LMAC),
      .REPLY_ADMISSION(REPLY_ADMISSION),
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .GROUP_AGGREGATE(GROUP_AGGREGATE),
      .CONTEXT_COUNT(CONTEXT_COUNT),
      .RETAINED_DIAGNOSTICS(RETAINED_DIAGNOSTICS)
  ) i_phy_datapath (
      .l_clk(l_clk),
      .source_resetn(source_resetn),
      .sample_valid(sample_valid),
      .phy_enabled_src(phy_enabled_src),
      .phy_cancel_src(phy_cancel_src),
      .phy_configure_src(phy_configure_src),
      .phy_cfg_src(phy_cfg_src),
      .phy_connect_src(phy_connect_src),
      .phy_crc32_src(phy_crc32_src),
      .phy_cfg_rejected_src(phy_cfg_rejected_src),
      .ft2_rx_no_pilot_src(ft2_rx_no_pilot_src),
      .phy_rate_src(phy_mode_src[1:0]),
      .rx_link_rate_src(rx_link_rate_src),
      .rx_ft2_link_src(rx_ft2_link_src),
      .rx_ft2_pilot4_src(rx_ft2_pilot4_src),
      .fast_rx_src(fast_rx_src),
      .source_rx_admission(rx_reservation_enable_src),
      .phy_seed_src(phy_seed_src),
      .rx_lmac_event_seed_src(rx_lmac_event_seed_src),
      .phy_lid_src(phy_lid_src),
      .phy_init_src(phy_init_src),
      .data_i(data_i),
      .data_q(data_q),
      .source_now_src(source_now_src),
      .phy_ready_src(phy_ready_src),
      .phy_cfg_busy_src(phy_cfg_busy_src),
      .phy_cfg_reject_src(phy_cfg_reject_src),
      .phy_live_src(phy_live_src),
      .parser_groups_drained_src(parser_groups_drained_src),
      .phy_backpressure_fault_src(phy_backpressure_fault_src),
      .phy_crc12_src(phy_crc12_src),
      .phy_crc24_src(phy_crc24_src),
      .phy_crc32_fail_src(phy_crc32_fail_src),
      .phy_unsupported_src(phy_unsupported_src),
      .phy_duplicates_src(phy_duplicates_src),
      .phy_gap_src(phy_gap_src),
      .phy_overflow_src(phy_overflow_src),
      // Publication verdicts and parser timing
      .rx_publish_valid_src(rx_publish_valid_src),
      .rx_transport_publish_valid_src(rx_transport_publish_valid_src),
      .rx_publish_allow_src(rx_publish_allow_src),
      .rx_transport_publish_allow_src(rx_transport_publish_allow_src),
      .ft2_frame_done(ft2_frame_done),
      .ft2_body_fail(ft2_body_fail),
      .ft2_truncated(ft2_truncated),
      .ft2_anchor(ft2_anchor),
      .ft2_terminal(ft2_terminal),
      .ft2_info(ft2_info),
      .rx_ft2_last32_src(rx_ft2_last32_src),
      .ev_header_ok_raw(ev_header_ok_raw),
      .ev_body_ok_raw(ev_body_ok_raw),
      .ev_body_fail_raw(ev_body_fail_raw),
      .ev_truncated_raw(ev_truncated_raw),
      .ev_last_raw(ev_last_raw),
      .rx_ev_sync_src(rx_ev_sync_src),
      .rx_ev_segment_src(rx_ev_segment_src),
      .rx_ev_info_src(rx_ev_info_src),
      .rx_ev_terminal_low_src(rx_ev_terminal_low_src),
      .rx_ev_header_ok_src(rx_ev_header_ok_src),
      .rx_ev_body_ok_src(rx_ev_body_ok_src),
      .rx_ev_body_fail_src(rx_ev_body_fail_src),
      .rx_ev_truncated_src(rx_ev_truncated_src),
      .rx_tap_byte_valid_src(rx_tap_byte_valid_src),
      .rx_tap_byte_data_src(rx_tap_byte_data_src),
      .rx_tap_byte_index_src(rx_tap_byte_index_src),
      .rx_agg_hdr_valid_src(rx_agg_hdr_valid_src),
      .rx_agg_body_valid_src(rx_agg_body_valid_src),
      .rx_agg_hdr_lanes_src(rx_agg_hdr_lanes_src),
      .rx_agg_hdr_agree_lanes_src(rx_agg_hdr_agree_lanes_src),
      .rx_agg_hdr_within24_lanes_src(rx_agg_hdr_within24_lanes_src),
      .rx_agg_body_ok_lanes_src(rx_agg_body_ok_lanes_src),
      .rx_agg_body_fail_lanes_src(rx_agg_body_fail_lanes_src),
      .rx_agg_body_trunc_lanes_src(rx_agg_body_trunc_lanes_src),
      .rx_agg_hdr_sync32_src(rx_agg_hdr_sync32_src),
      .rx_agg_body_sync32_src(rx_agg_body_sync32_src),
      .rx_agg_hdr_info_src(rx_agg_hdr_info_src),
      .rx_agg_body_info_src(rx_agg_body_info_src),
      .rx_agg_body_sync_low_src(rx_agg_body_sync_low_src),
      .rx_agg_terminal_low_src(rx_agg_terminal_low_src),
      .rx_diag_progress_src(rx_diag_progress_src),
      .rx_diag_frame_src(rx_diag_frame_src),
      .rx_diag_length_src(rx_diag_length_src),
      // Parser bank and queue offer
      .phy_input_valid_src(phy_input_valid_src),
      .phy_input_consume_src(phy_input_consume_src),
      .phy_input_sample_src(phy_input_sample_src),
      .phy_input_last_low(phy_input_last_low),
      .queue_consume(queue_consume),
      .queue_rd_addr(queue_rd_addr),
      .phy_input_rd_data_src(phy_input_rd_data_src),
      .queue_offer(queue_offer),
      .offer_idle(offer_idle),
      .queue_connect(queue_connect),
      .queue_crc32(queue_crc32),
      .queue_length(queue_length),
      .queue_info(queue_info),
      .queue_sample(queue_sample),
      .queue_segment(queue_segment),
      .queue_last_low(queue_last_low),
      // Frozen snapshot read port
      .retained_valid(retained_valid),
      .retained_connect(retained_connect),
      .retained_crc32(retained_crc32),
      .copy_pop(state_src == PHY_POP),
      .retained_length(retained_length),
      .phy_copy_addr_src(phy_copy_addr_src),
      .retained_info(retained_info),
      .retained_sample(retained_sample),
      .retained_segment(retained_segment),
      .retained_phase(retained_phase),
      .retained_data(retained_data),
      .phy_frame_valid_src(phy_frame_valid_src),
      .phy_frame_connect_src(phy_frame_connect_src),
      .phy_frame_crc32_src(phy_frame_crc32_src),
      .phy_frame_length_src(phy_frame_length_src),
      .phy_frame_info_src(phy_frame_info_src),
      .phy_frame_sample_src(phy_frame_sample_src),
      .phy_frame_segment_src(phy_frame_segment_src),
      .phy_frame_phase_src(phy_frame_phase_src),
      .phy_read_data_src(phy_read_data_src)
  );
  wire slot_ready_src, slot_done_src;
  wire [1:0] slot_code_src;
  wire snapshot_release = SECURITY && source_secure && state_src == SLOT_WAIT && slot_done_src &&
        slot_code_src == 0 && cmd_phy_arg_src[2:0] == 2;
  always @(posedge s_axi_aclk)
    if (!cpu_resetn) snapshot_scrub_cpu <= 0;
    else snapshot_scrub_cpu <= {snapshot_scrub_cpu[0], snapshot_scrub};
  wire phy_frame_pop_src = !RX_RETAIN_SLOTS && state_src == PHY_POP && !phy_cancel_src;
  reg slot_request_src, slot_copy_done_src;
  // Phase 6 fences requests here and waits for the producer FSM, pinned copy
  // and publication acknowledgements. Retained ownership is NOT a drain fault.
  wire snapshot_busy = state_src == SLOT_ISSUE || state_src == SLOT_WAIT ||
      (RETAINED_IO_ONLY && state_src == TRANSPORT_HEADER) ||
      state_src == PHY_WAIT || state_src == PHY_COPY || state_src == PHY_SEAL ||
      state_src == PHY_POP || slot_request_src || slot_copy_done_src || phy_ram_we_src;
  wire groups_drained_next;
  always @(posedge l_clk)
    if (!source_resetn) rx_groups_drained_src <= 0;
    else rx_groups_drained_src <= groups_drained_next;

  wire queue_failure_valid, queue_failure_crc;
  wire [63:0] queue_failure_anchor;
  wire [23:0] queue_failure_terminal;
  wire [19:0] queue_failure_info;
  wire [OBJECT_ID_WIDTH-1:0] queue_current_id, queue_lookahead_id, queue_reply_id, queue_acked_id;

  sle_pl_io_rx_window_arb #(
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .RX_RETAIN_SLOTS(RX_RETAIN_SLOTS),
      .SECURITY(SECURITY),
      .RX_LMAC(RX_LMAC),
      .TX_LMAC(TX_LMAC),
      .OBJECT_ID_WIDTH(OBJECT_ID_WIDTH)
  ) i_window_arb (
      .l_clk(l_clk),
      .source_resetn(source_resetn),
      .source_anchor_load(source_anchor_load),
      .rx_reserve_request_src(rx_reserve_request_src),
      .queue_reserve_ready(queue_reserve_ready),
      .rx_reservation_enable_src(rx_reservation_enable_src),
      .rx_reserve_token_src(rx_reserve_token_src),
      .rx_credit_token_src(rx_credit_token_src),
      .rx_observation_retire_src(rx_observation_retire_src),
      .rx_credit_mask_src(rx_credit_mask_src),
      .rx_reservation_ok_src(rx_reservation_ok_src),
      .queue_reserve_request(queue_reserve_request),
      .rx_reserve_ready_src(rx_reserve_ready_src),
      .rx_retire_ready_src(rx_retire_ready_src),
      .rx_retire_done_src(rx_retire_done_src),
      .rx_retire_code_src(rx_retire_code_src),
      .queue_retire(queue_retire),
      // The coherent reply context is valid on the commit edge.
      .rx_epoch_src(rx_epoch_src),
      .rx_lmac_event_end_src(rx_lmac_event_end_src),
      .rx_observation_token_src(rx_observation_token_src),
      .rx_observation0_src(rx_observation0_src),
      .rx_reply_bank_queue(rx_reply_bank_queue),
      .rx_lmac_reply_nesn_src(rx_lmac_reply_nesn_src),
      .rx_lmac_reply_commit_src(rx_lmac_reply_commit_src),
      .rx_reply_prepared_queue(rx_reply_prepared_queue),
      .rx_event_epoch_queue(rx_event_epoch_queue),
      .rx_event_end_queue(rx_event_end_queue),
      .rx_reply_context_src(rx_reply_context_src),
      .rx_reply_bank_src(rx_reply_bank_src),
      .rx_reply_nesn_src(rx_reply_nesn_src),
      .rx_reply_commit_src(rx_reply_commit_src),
      .rx_reply_prepared_src(rx_reply_prepared_src),
      .queue_current_id(queue_current_id),
      .queue_lookahead_id(queue_lookahead_id),
      .queue_reply_id(queue_reply_id),
      .queue_acked_id(queue_acked_id),
      .rx_lmac_current_id_src(rx_lmac_current_id_src),
      .rx_lmac_lookahead_id_src(rx_lmac_lookahead_id_src),
      .rx_lmac_reply_id_src(rx_lmac_reply_id_src),
      .rx_lmac_acked_id_src(rx_lmac_acked_id_src),
      // Reply executor verdicts and provisional parser failures
      .rx_failure_valid_src(rx_failure_valid_src),
      .rx_failure_crc_src(rx_failure_crc_src),
      .rx_failure_anchor_src(rx_failure_anchor_src),
      .rx_failure_terminal_low_src(rx_failure_terminal_low_src),
      .rx_failure_info_src(rx_failure_info_src),
      .rx_observation_window_open_src(rx_observation_window_open_src),
      .rx_observation_window_close_src(rx_observation_window_close_src),
      .ev_body_fail_raw(ev_body_fail_raw),
      .ev_truncated_raw(ev_truncated_raw),
      .rx_ev_sync_src(rx_ev_sync_src),
      .ev_last_raw(ev_last_raw),
      .rx_ev_info_src(rx_ev_info_src),
      .rx_ft2_link_src(rx_ft2_link_src),
      .ft2_body_fail(ft2_body_fail),
      .ft2_truncated(ft2_truncated),
      .ft2_anchor(ft2_anchor),
      .ft2_terminal(ft2_terminal),
      .ft2_info(ft2_info),
      .queue_failure_valid(queue_failure_valid),
      .queue_failure_crc(queue_failure_crc),
      .queue_failure_anchor(queue_failure_anchor),
      .queue_failure_terminal(queue_failure_terminal),
      .queue_failure_info(queue_failure_info),
      // Queue, host and snapshot fences
      .rx_freeze_src(rx_freeze_src),
      .rx_lmac_take_src(rx_lmac_take_src),
      .rx_reply_groups_drained_src(rx_reply_groups_drained_src),
      .source_bidir(rx_lmac_bidirectional_src),
      .source_destroy(source_destroy),
      .snapshot_busy(snapshot_busy),
      .snapshot_scrub(snapshot_scrub),
      .snapshot_destroyed(snapshot_destroyed),
      .phy_cfg_src(phy_cfg_src),
      .phy_cfg_busy_src(phy_cfg_busy_src),
      .phy_cancel_src(phy_cancel_src),
      .offer_idle(offer_idle),
      .parser_groups_drained_src(parser_groups_drained_src),
      .queue_local_drained(queue_local_drained),
      .queue_lmac_quiet(queue_lmac_quiet),
      .queue_host_drained_src(queue_host_drained_src),
      .queue_host_transport_idle(queue_host_transport_idle),
      .rx_processing_quiet_queue(rx_processing_quiet_queue),
      .rx_processing_drained_src(rx_processing_drained_src),
      .rx_lmac_quiet_src(rx_lmac_quiet_src),
      .rx_context_drained_source(rx_context_drained_source),
      .rx_context_erased_source(rx_context_erased_source),
      .groups_drained_next(groups_drained_next)
  );

  sle_phy_rx_frame_queue #(
      .LONG_TX(LONG_TX),
      .CONTEXT_COUNT(CONTEXT_COUNT),
      .RESIDENT_CACHE(RETAINED_IO_ONLY && SECURITY && BRAM_CONTEXT && CONTEXT_COUNT > 1),
      .CRYPTO_CONTEXT_COUNT(CONTEXT_COUNT),
      .ID_WIDTH(OBJECT_ID_WIDTH),
      .BRAM_CONTEXT(BRAM_CONTEXT),
      .SECURITY_COUNTERS(SECURITY_COUNTERS),
      .CHECK_DUPLICATE_IN_HW(CHECK_DUPLICATE_IN_HW),
      .RETAINED_DIAGNOSTICS(RETAINED_DIAGNOSTICS),
      .RETAIN_SLOTS(RX_RETAIN_SLOTS),
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .RX_LMAC(RX_LMAC),
      .TX_LMAC(TX_LMAC),
      .SECURITY(SECURITY),
      // At 1M SLE, l_clk runs at 8 MHz. AES8 and its scrub use fast_clk.
      .FAST_AES(SECURITY),
      .SHARED_AES(SHARED_AES)
  ) i_phy_queue (
      .ccm_aes_request(ccm_aes_request),
      .ccm_aes_reply(ccm_aes_reply),
      .fast_clk(s_axi_aclk),
      .clk(l_clk),
      .take_pending(1'b0),
      .take_ready(),
      .host_drained(queue_host_drained_src),
      .context_switch_valid(rx_switch_request_queue),
      .context_switch_idle(rx_switch_idle_queue),
      .context_switch_slot(rx_switch_slot_queue),
      .context_switch_accept(rx_switch_accept_queue),
      .active_context_slot(rx_active_slot_queue),
      .host_transport_idle(queue_host_transport_idle),
      .groups_drained(queue_local_drained),
      .rst(!source_resetn),
      // Reconfiguration reaches this queue only after it drains. Reset the
      // parser with phy_cfg_src without cancelling the retained LMAC owner.
      .cancel(phy_cancel_src || (phy_cfg_src && !reconfig_src && !timed_cfg_src)),
      .s_valid(queue_offer && !fast_rx_src),
      .s_consume(queue_consume),
      .s_connect(queue_connect),
      .s_crc32(queue_crc32),
      .s_length(queue_length),
      .s_info(queue_info),
      .s_sample(queue_sample),
      .s_segment(queue_segment),
      // Phase is relative to the discriminator stream. Queue timestamps stay native.
      .s_phase(ft1_1m_16_src ? queue_sample[3:2] : queue_sample[1:0]),
      .s_rd_addr(queue_rd_addr),
      .s_rd_data(phy_input_rd_data_src),
      .frame_valid(retained_valid),
      .frame_ready(phy_frame_pop_src),
      .frame_connect(retained_connect),
      .frame_crc32(retained_crc32),
      .frame_length(retained_length),
      .frame_info(retained_info),
      .frame_sample(retained_sample),
      .frame_segment(retained_segment),
      .frame_phase(retained_phase),
      .rd_addr(phy_copy_addr_src),
      .rd_data(retained_data),
      .slot_request(slot_request_src),
      .slot_op(cmd_phy_arg_src[2:0]),
      .slot_index(cmd_phy_arg_src[3]),
      .slot_generation(cmd_phy_init_src),
      .slot_ready(slot_ready_src),
      .slot_done(slot_done_src),
      .slot_code(slot_code_src),
      .copy_done(slot_copy_done_src),
      .held(rx_slot_held_src),
      .exhausted(rx_slot_exhausted_src),
      .generation0(rx_slot_generation0_src),
      .generation1(rx_slot_generation1_src),
      .published(rx_slot_published_src),
      .published_slot(rx_slot_published_index_src),
      .oldest_slot(rx_slot_oldest_src),
      .reserve_request(queue_reserve_request),
      .reserve_token(rx_reserve_token_src),
      .reserve_mask(rx_reserve_mask_src),
      .reserve_ready(queue_reserve_ready),
      .reserve_done(rx_reserve_done_src),
      .credit_token(rx_credit_token_src),
      .credit_mask(rx_credit_mask_src),
      .reservation_ok(rx_reservation_ok_src),
      .observation_retire(queue_retire),
      .observation_token(rx_observation_token_src),
      .observation_window_open(rx_observation_window_open_src),
      .observation_window_close(rx_observation_window_close_src),
      .observation_self(rx_observation_self_src),
      .s_last_low(queue_last_low),
      .failure_valid(queue_failure_valid),
      .failure_crc(queue_failure_crc),
      .failure_anchor(queue_failure_anchor),
      .failure_terminal_low(queue_failure_terminal),
      .failure_info(queue_failure_info),
      .capacity_drops(rx_capacity_drops_src),
      .observation_valid(rx_observation_valid_src),
      .observation_length0(rx_observation_length0_src),
      .observation_length1(rx_observation_length1_src),
      .observation0(rx_observation0_src),
      .observation1(rx_observation1_src),
      // Ordered processing bundle; source new admission closes independently.
      .freeze(RX_RESERVATIONS && rx_freeze_queue),
      .freeze_keep_window(rx_freeze_keep_window_queue),
      .lmac_enable(rx_lmac_enable_src),
      // Mode 3 does not install an ARQ owner. Between acknowledged slot
      // changes keep the physical selector out of the unused ARQ level reset.
      .lmac_reset(rx_lmac_reset_src && !(CONTEXT_COUNT > 1 && rx_retained_schedule_queue)),
      .lmac_install(rx_lmac_install_src),
      .lmac_initial_sn(rx_lmac_initial_sn_src),
      .lmac_initial_nesn(rx_lmac_initial_nesn_src),
      .lmac_allow(rx_lmac_allow_src && rx_lmac_enable_src && rx_reservation_enable_src &&
                  rx_absolute_valid_src && rx_epoch_valid_src && rx_lmac_before_end_src &&
                  !rx_freeze_src),
      .lmac_connection(rx_lmac_connection_src[OBJECT_ID_WIDTH-1:0]),
      .lmac_ready(rx_lmac_ready_src),
      .lmac_quiet(queue_lmac_quiet),
      .lmac_state(rx_lmac_state_src),
      .lmac_counters(rx_lmac_counters_src),
      .lmac_bidirectional(rx_lmac_bidirectional_src),
      .lmac_reserve(rx_lmac_reserve_src),
      .lmac_seal(rx_lmac_seal_src),
      .lmac_prepare(rx_lmac_prepare_src),
      .lmac_take(rx_lmac_take_src),
      .lmac_frame_id(rx_lmac_frame_id_src[OBJECT_ID_WIDTH-1:0]),
      .lmac_take_id(rx_lmac_take_id_src[OBJECT_ID_WIDTH-1:0]),
      .lmac_seal_counter(rx_lmac_seal_counter_src),
      .lmac_reserve_accept(rx_lmac_reserve_accept_src),
      .lmac_reserve_reject(rx_lmac_reserve_reject_src),
      .lmac_reserve_sn(rx_lmac_reserve_sn_src),
      .lmac_reserve_counter(rx_lmac_reserve_counter_src),
      .lmac_seal_accept(rx_lmac_seal_accept_src),
      .lmac_seal_reject(rx_lmac_seal_reject_src),
      .lmac_prepare_accept(rx_lmac_prepare_accept_src),
      .lmac_prepare_reject(rx_lmac_prepare_reject_src),
      .lmac_take_accept(rx_lmac_take_accept_src),
      .lmac_take_reject(rx_lmac_take_reject_src),
      .lmac_current_valid(rx_lmac_current_valid_src),
      .lmac_current_sn(rx_lmac_current_sn_src),
      .lmac_lookahead_valid(rx_lmac_lookahead_valid_src),
      .lmac_lookahead_sn(rx_lmac_lookahead_sn_src),
      .lmac_expected_nesn(rx_lmac_expected_nesn_src),
      .lmac_current_id(queue_current_id),
      .lmac_lookahead_id(queue_lookahead_id),
      .lmac_reply_commit(rx_lmac_reply_commit_src),
      .lmac_reply_valid(rx_lmac_reply_valid_src),
      .lmac_reply_nesn(rx_lmac_reply_nesn_src),
      .lmac_reply_id(queue_reply_id),
      .lmac_ack_valid(rx_lmac_ack_valid_src),
      .lmac_acked_id(queue_acked_id),

      .security(rx_lmac_security_src),
      .security_destroy(rx_lmac_destroy_src),
      .sec_tx_job(sec_tx_job_src),
      .sec_tx_job_ready(sec_tx_job_ready_src),
      .sec_tx_job_reject(sec_tx_job_reject_src),
      .sec_tx_cached(sec_tx_cached_src),
      .sec_tx_cache_slot(sec_tx_cache_slot_src),
      .sec_tx_id(sec_tx_id_src),
      .sec_tx_ref(sec_tx_ref_src),
      .sec_tx_length(sec_tx_length_src),
      .sec_tx_byte_valid(sec_tx_byte_valid_src),
      .sec_tx_byte_last(sec_tx_byte_last_src),
      .sec_tx_byte_data(sec_tx_byte_data_src),
      .sec_tx_byte_ready(sec_tx_byte_ready_src),
      .sec_tx_result_valid(sec_tx_result_valid_src),
      .sec_tx_result_failed(sec_tx_result_failed_src),
      .sec_tx_result_ack(sec_tx_result_ack_src),
      .sec_tx_read(sec_tx_read_src),
      .sec_tx_read_index(sec_tx_read_index_src),
      .sec_tx_read_ready(sec_tx_read_ready_src),
      .sec_tx_read_valid(sec_tx_read_valid_src),
      .sec_tx_read_data(sec_tx_read_data_src),
      .sec_tx_read_accept(sec_tx_read_accept_src),
      .retained_secure_drained(rx_secure_drained_src),
      .mic_blocked(rx_mic_blocked_src),
      .erase_write(rx_erase_write_src),
      .erase_address(rx_erase_address_src),
      .candidate_meta(rx_candidate_meta_src),
      .candidate_restore(rx_candidate_restore_src),
      .sec_tx_access_settled(sec_tx_access_settled_src),
      .security_live(rx_lmac_enable_src && rx_lmac_security_src[720] && (&security_epoch_match)),
      .diagnostic_hold(rx_diag_hold_src),
      .diagnostic_state(rx_diag_queue_src)
  );
  assign rx_crc32_src  = phy_crc32_src;
  assign rx_cancel_src = !phy_live_src;
  // One-edge pulse whenever the chain marks a new input gap.
  reg [31:0] gap_seen_src;
  always @(posedge l_clk)
    if (!source_resetn) begin
      gap_seen_src <= 0;
      rx_gap_src   <= 0;
    end else begin
      gap_seen_src <= phy_gap_src;
      rx_gap_src   <= phy_gap_src != gap_seen_src;
    end
  assign rx_now32_src = source_now_src[31:0];
  assign rx_abs_now32_src = observation_pairs_src[31:0];
  assign rx_base32_src = source_base[31:0];
  assign rx_now_src = source_now_src;
  assign rx_now_valid_src = phy_live_src && source_anchored;
  // I5 history lives in the pre-increment absolute observation domain.
  // STOP/FLUSH/INIT and PHY disable do not invalidate it. Actual profile,
  // clock/health faults and exhaustion do; this is not an RF timebase.
  assign rx_absolute_now_src = observation_pairs_src;
  assign rx_source_base_src = source_base;
  assign rx_absolute_valid_src = source_resetn && profile_ok && !raw_adc_reset && !source_fault &&
        !source_fault_sticky_src && !observation_full_src;
  assign rx_epoch_src = source_epoch;
  assign rx_epoch_valid_src = source_epoch_valid && !source_fault;
  sle_pl_io_epoch_observer i_epoch (
      .l_clk(l_clk),
      .resetn(source_resetn),
      .profile_supported(profile_ok),
      .input_alignment_valid(alignment_ok),
      .sample_pair_valid(pair_valid_src),
      .input_error(input_error),
      .epoch_base(observation_pairs_src),
      .anchored(source_anchored),
      .anchored_base(source_base),
      .anchored_load(source_anchor_load),
      .epoch_load(epoch_load_src),
      .epoch_value(cmd_epoch_src),
      .flush_req(flush_req_src),
      .isolated(cmd_flags_src),
      .flush_ack(source_flush_ack),
      .fault(epoch_fault),
      .fault_reason(source_fault_reason),
      .epoch_valid(source_epoch_valid),
      .epoch(source_epoch),
      .source_samples(source_samples)
  );
  wire [31:0] state_word = {
    8'd0,
    (phy_enabled_src ? phy_mode_src : 4'b0000),
    4'd0,
    source_fault_reason,
    phy_enabled_src,
    source_anchored,
    aligned_src,
    profile_ok,
    pack_hold_src,
    source_fault,
    source_epoch_valid,
    1'b0
  };
  wire [31:0] monitor_word = {
    24'd0, valid_q, valid_i, raw_adc_reset, fir_active, actual_enable_mask
  };
  // Both paths pin the frame until POP. Snapshot fields with the same
  // lifetime share their load and synchronous clear, including copy aborts.
  wire phy_read_header = state_src == EXEC && cmd_command_src == PHY_READ &&
                         (!RETAINED_IO_ONLY || fast_rx_src);
  wire phy_read_owner = phy_enabled_src && source_epoch_valid &&
      source_anchored && profile_ok && !pack_hold_src && epoch_matches;
  wire slot_header = state_src == SLOT_WAIT && slot_done_src && slot_code_src == 0 &&
                     cmd_phy_arg_src[2:0] == 0;
  wire copy_lost = (!RX_RETAIN_SLOTS && phy_cancel_src) || !phy_frame_valid_src;
  wire transport_frame_present;
  wire copy_active = (RETAINED_IO_ONLY && state_src == TRANSPORT_HEADER && transport_frame_present) || state_src == PHY_WAIT || state_src == PHY_COPY ||
                     state_src == PHY_SEAL || state_src == PHY_POP;
  wire clear_header = !source_resetn || (copy_active && copy_lost) ||
                      (phy_read_header && (source_fault || !phy_read_owner));
  wire load_header = phy_read_header || slot_header;
  wire clear_frame = clear_header || (phy_read_header && !phy_frame_valid_src);

  wire copy_start = slot_header ||
      (phy_read_header && !source_fault && phy_read_owner && phy_frame_valid_src);
  sle_pl_io_rx_payload_ram #(
      .SECURITY(SECURITY),
      .RX_RETAIN_SLOTS(RX_RETAIN_SLOTS),
      .RETAINED_IO_ONLY(RETAINED_IO_ONLY)
  ) i_payload_ram (
      .l_clk(l_clk),
      .source_resetn(source_resetn),
      .source_idle(state_src == IDLE),
      .source_destroy(source_destroy),
      .snapshot_release(snapshot_release),
      .phy_ram_we_src(phy_ram_we_src),
      .phy_ram_waddr_src(phy_ram_waddr_src),
      .snapshot_scrub(snapshot_scrub),
      .snapshot_destroyed(snapshot_destroyed),
      .copy_start(copy_start),
      .copy_byte(state_src == PHY_COPY && !copy_lost),
      .copy_last(phy_copy_last_src),
      .erase_done(state_src == SLOT_ERASE && !snapshot_scrub),
      .phy_cancel_src(phy_cancel_src),
      .phy_frame_valid_src(phy_frame_valid_src),
      .phy_copy_addr_src(phy_copy_addr_src),
      .phy_read_data_src(phy_read_data_src),
      // CPU side, including the synchronized scrub indication
      .s_axi_aclk(s_axi_aclk),
      .scrub_cpu(snapshot_scrub_cpu[1]),
      .rx_slot_read_cpu(rx_slot_read_cpu),
      .fast_read_cpu(fast_read_cpu),
      .phy_ram_re_cpu(phy_ram_re_cpu),
      .rx_slot_addr_cpu(rx_slot_addr_cpu),
      .s_axi_araddr(s_axi_araddr),
      .phy_ram_rdata_cpu(phy_ram_rdata_cpu)
  );

  wire transport_words_done;
  generate
    if (RETAINED_IO_ONLY) begin : transport_snapshot
      // Only passive PHY_READ publishes a header to AXI. Retained COPY uses
      // the held SLOT_FIELDS bundle and never writes this RAM.
      localparam ADDR_BITS = MULTIRATE_RX ? 6 : 5;
      reg [4:0] addr;
      reg frame_present;
      assign transport_frame_present = MULTIRATE_RX && frame_present;
      wire writing_header = MULTIRATE_RX && state_src == TRANSPORT_HEADER;
      assign transport_words_done = addr == (writing_header ? 5'd23 : 5'd18);
      always @(posedge l_clk) begin
        if (phy_read_header) frame_present <= phy_frame_valid_src;
        if (state_src == DONE || phy_read_header) addr <= 0;
        else if (writing_header || state_src == TRANSPORT_STATUS) addr <= addr + 1'b1;
      end

      (* ram_style = "distributed" *) reg [31:0] transport_snap_ram[0:(1<<ADDR_BITS)-1];
      wire [5:0] write_addr = {writing_header, addr};
      wire [5:0] read_addr = transport_header_read ?
          {1'b1, s_axi_araddr[6:2]} : {1'b0, s_axi_araddr[6:2] - 5'd8};
      always @(posedge l_clk)
        if (source_resetn && (writing_header || state_src == TRANSPORT_STATUS))
          transport_snap_ram[write_addr[ADDR_BITS-1:0]] <= writing_header ? phy_snapshot_src[addr*32+:32] :
                                                            snapshot_src[addr*32+:32];
      assign transport_snapshot_data = transport_snap_ram[read_addr[ADDR_BITS-1:0]];
    end else begin : legacy_snapshot
      assign transport_snapshot_data = 0;
      assign transport_frame_present = 0;
      assign transport_words_done = 0;
    end
  endgenerate
  always @(posedge l_clk) begin
    if (clear_header) phy_snapshot_src[0+:32] <= 0;
    else if (load_header) phy_snapshot_src[0+:32] <= 32'h00010003;
    if (clear_frame) begin
      phy_snapshot_src[32+:32]   <= 0;
      phy_snapshot_src[192+:224] <= 0;
    end else if (load_header) begin
      phy_snapshot_src[32+:32]  <= {26'd0, phy_frame_connect_src, phy_frame_crc32_src, 4'd7};
      phy_snapshot_src[192+:64] <= phy_frame_sample_src;
      phy_snapshot_src[256+:64] <= phy_frame_segment_src;
      phy_snapshot_src[320+:32] <= {21'd0, phy_frame_length_src};
      phy_snapshot_src[352+:32] <= {12'd0, phy_frame_info_src};
      phy_snapshot_src[384+:32] <= {30'd0, phy_frame_phase_src};
    end
    if (clear_header || slot_header) begin
      phy_snapshot_src[64+:128]  <= 0;
      phy_snapshot_src[416+:352] <= 0;
    end else if (phy_read_header) begin
      phy_snapshot_src[64+:64]  <= source_epoch;
      phy_snapshot_src[128+:64] <= source_base;
      phy_snapshot_src[416+:32] <= {8'd0, cmd_seq_src};
      phy_snapshot_src[448+:32] <= phy_crc12_src;
      phy_snapshot_src[480+:32] <= phy_crc24_src;
      phy_snapshot_src[512+:32] <= phy_overflow_src;
      phy_snapshot_src[544+:32] <= phy_gap_src;
      phy_snapshot_src[576+:64] <= source_now_src;
      phy_snapshot_src[640+:32] <= phy_crc32_fail_src;
      phy_snapshot_src[672+:32] <= phy_unsupported_src;
      phy_snapshot_src[704+:32] <= {31'd0, phy_cfg_rejected_src};
      phy_snapshot_src[736+:32] <= phy_duplicates_src;
    end
  end
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      req_sync_src <= 0;
      req_seen_src <= 0;
      ack_toggle_src <= 0;
      cmd_command_src <= 0;
      cmd_epoch_src <= 0;
      cmd_flags_src <= 0;
      cmd_seq_src <= 0;
      cmd_phy_arg_src <= 0;
      cmd_phy_link_src <= 0;
      cmd_phy_init_src <= 0;
      phy_connect_src <= 0;
      phy_mode_src <= 0;
      phy_crc32_src <= 0;
      phy_lid_src <= 0;
      ft2_rate_src <= 1;
      phy_init_src <= 0;
      result_src <= 0;
      snapshot_src <= 0;
      owner_ok_snapshot_src <= 0;
      state_src <= IDLE;
      timer_src <= 0;
      pack_hold_src <= 1;
      aligned_src <= 0;
      flush_req_src <= 0;
      phy_enabled_src <= 0;
      phy_cfg_src <= 0;
      timed_cfg_src <= 0;
      phy_seed_src <= 0;
      ft2_rx_no_pilot_src <= 0;
      slot_request_src <= 0;
      slot_copy_done_src <= 0;
      phy_copy_addr_src <= 0;
      phy_copy_length_src <= 0;
      phy_cfg_rejected_src <= 0;
    end else begin
      slot_request_src <= 0;
      // Return the COPY reference on every exit, including loss before POP.
      // The queue still owns the frame until ACK, RELEASE and producer drain.
      slot_copy_done_src <= RX_RETAIN_SLOTS && cmd_command_src == SLOT_COMMAND &&
          copy_active && (copy_lost || state_src == PHY_POP);
      if (phy_cfg_src) phy_cfg_rejected_src <= 0;
      else if (phy_cfg_reject_src) phy_cfg_rejected_src <= 1;
      phy_cfg_src   <= 0;
      timed_cfg_src <= 0;
      req_sync_src  <= {req_sync_src[0], req_toggle_cpu};
      // Unexpected path changes fault the existing epoch. Preserve
      // aligned prior for deliberate STOP, but raw reset still invalidates it.
      if (source_fault ||
                (source_epoch_valid && (!profile_ok || raw_adc_reset || input_error))) begin
        pack_hold_src   <= 1;
        phy_enabled_src <= 0;
      end
      // Absolute sample-domain commit. Only the parser/waveform mode changes.
      // The retained queue and its LID, CRC, security and sequence state stay live.
      if (FT2_ACTIVE && rx_timed_change_src) begin
        phy_mode_src  <= timed_mode_src;
        ft2_rate_src  <= 2;
        phy_cfg_src   <= 1;
        timed_cfg_src <= 1;
      end
      case (state_src)
        IDLE:
        if (req_sync_src[1] != req_seen_src) begin
          // Payload held since CPU toggle; 2-flop sync + this edge precedes EXEC.
          cmd_command_src <= mb_command_cpu;
          cmd_epoch_src <= mb_epoch_cpu;
          cmd_flags_src <= mb_flags_cpu;
          cmd_seq_src <= mb_seq_cpu;
          cmd_phy_arg_src <= mb_phy_arg_cpu;
          cmd_phy_link_src <= mb_phy_link_cpu;
          cmd_phy_init_src <= mb_phy_init_cpu;
          req_seen_src <= req_sync_src[1];
          state_src <= EXEC;
          result_src <= OK;
        end
        EXEC:
        case (cmd_command_src)
          INIT: begin
            if (phy_enabled_src || source_epoch_valid) begin
              result_src <= BAD_STATE;
              state_src  <= DONE;
            end else if (source_fault) begin
              result_src <= SOURCE_FAULT;
              state_src  <= DONE;
            end else if (!cmd_flags_src) begin
              result_src <= NOT_ISOLATED;
              state_src  <= DONE;
            end else if (!profile_ok || raw_adc_reset || input_error) begin
              result_src <= BAD_PROFILE;
              state_src  <= DONE;
            end else if (!epoch_newer) begin
              result_src <= BAD_EPOCH;
              state_src  <= DONE;
            end else begin
              pack_hold_src <= 1;
              aligned_src <= 0;
              timer_src <= 0;
              state_src <= HOLD_INIT;
            end
          end
          STOP: begin
            phy_enabled_src <= 0;
            phy_mode_src <= 0;
            timer_src <= 0;
            state_src <= HOLD_STOP;
          end
          FLUSH: begin
            if (phy_enabled_src) begin
              result_src <= BAD_STATE;
              state_src  <= DONE;
            end else if (!cmd_flags_src) begin
              result_src <= NOT_ISOLATED;
              state_src  <= DONE;
            end else begin
              pack_hold_src <= 1;
              timer_src <= 0;
              state_src <= HOLD_FLUSH;
            end
          end
          SNAPSHOT: state_src <= DONE;
          PHY_ENABLE, PHY_RECONFIG: begin
            if (source_fault) result_src <= SOURCE_FAULT;
            else if (!profile_ok || raw_adc_reset || input_error) result_src <= BAD_PROFILE;
            else if (bad_phy_request_src) result_src <= BAD_STATE;
            else begin
              if (!reconfig_src) phy_enabled_src <= 1;
              phy_cfg_src <= 1;
              phy_seed_src <= cmd_phy_arg_src[6:0];
              ft2_rx_no_pilot_src <= cmd_phy_arg_src[7];
              phy_mode_src <= cmd_phy_mode_src;
              phy_connect_src <= cmd_phy_link_src[24];
              phy_crc32_src <= cmd_phy_link_src[25];
              phy_lid_src <= cmd_phy_link_src[23:0];
              ft2_rate_src <= cmd_ft2_rate_src;
              phy_init_src <= cmd_phy_init_src;
            end
            state_src <= DONE;
          end
          SLOT_COMMAND: begin
            state_src <= RX_RETAIN_SLOTS ? SLOT_ISSUE : DONE;
          end
          PHY_READ:
          if (RETAINED_IO_ONLY && !fast_rx_src) begin
            result_src <= BAD_STATE;
            state_src  <= DONE;
          end else begin
            if (source_fault) begin
              result_src <= SOURCE_FAULT;
              state_src  <= DONE;
            end else if (!phy_read_owner) begin
              result_src <= BAD_STATE;
              state_src  <= DONE;
            end else begin
              if (phy_frame_valid_src) begin
                phy_copy_addr_src <= 0;
                phy_copy_length_src <= phy_frame_length_src;
                state_src <= RETAINED_IO_ONLY ? TRANSPORT_HEADER : phy_frame_length_src == 0 ? PHY_POP : PHY_WAIT;
              end else state_src <= RETAINED_IO_ONLY ? TRANSPORT_HEADER : DONE;
            end
          end
          default: begin
            result_src <= BAD_STATE;
            state_src  <= DONE;
          end
        endcase
        HOLD_INIT: begin
          if (health_fault_src) begin
            result_src <= SOURCE_FAULT;
            state_src  <= DONE;
          end else if (timer_src < 7) timer_src <= timer_src + 1'b1;
          else begin
            pack_hold_src <= 0;
            timer_src <= 0;
            state_src <= RELEASE_INIT;
          end
        end
        RELEASE_INIT: begin
          if (health_fault_src) begin
            result_src <= SOURCE_FAULT;
            pack_hold_src <= 1;
            state_src <= DONE;
          end else if (!profile_ok || raw_adc_reset || input_error) begin
            result_src <= BAD_PROFILE;
            pack_hold_src <= 1;
            state_src <= DONE;
          end else if (timer_src < 7) timer_src <= timer_src + 1'b1;
          else begin
            aligned_src <= 1;
            state_src   <= WAIT_ANCHOR;
          end
        end
        WAIT_ANCHOR: begin
          if (health_fault_src) begin
            result_src <= SOURCE_FAULT;
            pack_hold_src <= 1;
            aligned_src <= 0;
            state_src <= DONE;
          end else if (!profile_ok || raw_adc_reset || input_error) begin
            result_src <= BAD_PROFILE;
            pack_hold_src <= 1;
            aligned_src <= 0;
            state_src <= DONE;
          end else if (epoch_load_src) state_src <= LOAD_INIT;
        end
        LOAD_INIT: state_src <= CHECK_INIT;
        CHECK_INIT: begin
          if (source_fault) result_src <= SOURCE_FAULT;
          else if (!source_anchored || !epoch_matches) result_src <= BAD_EPOCH;
          state_src <= DONE;
        end
        HOLD_STOP: state_src <= DONE;  // Keep the observation epoch live.
        HOLD_FLUSH: begin
          if (timer_src < 7) timer_src <= timer_src + 1'b1;
          else begin
            flush_req_src <= 1;
            state_src <= WAIT_FLUSH;
          end
        end
        WAIT_FLUSH:
        if (source_flush_ack) begin
          flush_req_src <= 0;
          aligned_src <= 0;
          state_src <= DONE;
        end
        SLOT_ISSUE: begin
          // Ready is source-registered; issue on the following edge.
          // The queue holds ready across this registered request latency.
          if (slot_ready_src) begin
            slot_request_src <= 1;
            state_src <= SLOT_WAIT;
          end
        end
        SLOT_WAIT:
        if (slot_done_src) begin
          result_src <= {6'd0, slot_code_src};
          if (slot_code_src == 0 && cmd_phy_arg_src[2:0] == 0) begin
            phy_copy_addr_src <= 0;
            phy_copy_length_src <= phy_frame_length_src;
            state_src <= phy_frame_length_src == 0 ? PHY_POP : PHY_WAIT;
          end else state_src <= snapshot_release ? SLOT_ERASE : DONE;
        end
        SLOT_ERASE: if (!snapshot_scrub) state_src <= DONE;
        TRANSPORT_HEADER: begin
          if (transport_frame_present && copy_lost) begin
            result_src <= SOURCE_FAULT;
            state_src  <= DONE;
          end else if (transport_words_done)
            state_src <= !transport_frame_present ? DONE : phy_copy_length_src == 0 ? PHY_POP : PHY_WAIT;
        end
        PHY_WAIT: begin
          if (copy_lost) begin
            result_src <= SOURCE_FAULT;
            state_src  <= DONE;
          end else state_src <= PHY_COPY;
        end
        PHY_COPY: begin
          if (copy_lost) begin
            result_src <= SOURCE_FAULT;
            state_src  <= DONE;
          end else begin
            if (phy_copy_last_src) state_src <= PHY_SEAL;
            else begin
              phy_copy_addr_src <= phy_copy_addr_src + 1'b1;
              state_src <= PHY_WAIT;
            end
          end
        end
        PHY_SEAL: begin
          // Registered final WE writes RAM on this edge, before the POP edge.
          if (copy_lost) begin
            result_src <= SOURCE_FAULT;
            state_src  <= DONE;
          end else state_src <= PHY_POP;
        end
        PHY_POP: begin
          if (copy_lost) begin
            result_src <= SOURCE_FAULT;
          end
          state_src <= DONE;
        end
        DONE: begin
          if (cmd_command_src != SLOT_COMMAND) begin
            snapshot_src <= {
              source_base,
              26'd0,
              observation_flags_src,
              observation_clocks_src,
              observation_pairs_src,
              {192'd0, RETAINED_IO_ONLY ? 64'd0 : source_samples},
              source_epoch,
              monitor_word,
              state_word
            };
            owner_ok_snapshot_src <= (state_word[7:0] & 8'hfe) == 8'hf2;
          end
          state_src <= (RETAINED_IO_ONLY && cmd_command_src != SLOT_COMMAND) ? TRANSPORT_STATUS : ACK;
        end
        TRANSPORT_STATUS: if (transport_words_done) state_src <= ACK;
        ACK: begin
          ack_toggle_src <= ~ack_toggle_src;
          state_src <= IDLE;
        end
        default: state_src <= IDLE;
      endcase
    end
  end
endmodule
