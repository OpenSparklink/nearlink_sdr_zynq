// SPDX-License-Identifier: AGPL-3.0-only
// Compact retained-event transport. The receive queue and DAC share l_clk.
module sle_io_transport #(
    parameter integer SELF_MASK_TAIL_PAIRS = -1,
    parameter integer SECURITY_DATAPATH = 0,
    parameter integer SYNTH_RO = 1,
    parameter integer MULTIRATE_RX = 0,
    parameter integer MULTIRATE_LINK = 0,
    parameter integer FT2_LINK = 0,
    parameter integer LONG_TX = 0,
    parameter integer TIMED_PHY_ENABLE = 0,
    parameter integer TIMED_FASTLOCK = 0,
    parameter integer PS_RETAINED_SCHEDULE = 1,
    parameter integer RX_RESERVATIONS = 1,
    parameter integer RX_LMAC = 1,
    parameter integer TX_LMAC = 1,
    parameter integer CONTEXT_COUNT = 8,
    parameter [255:0] BUILD_ID = 0,
    parameter integer DMA_MASTER = 0
) (
    // verilog_format: off
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF S_AXI:M_AXI_DMA, ASSOCIATED_RESET s_axi_aresetn" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *) input wire s_axi_aclk,
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 s_axi_aresetn RST" *) input wire s_axi_aresetn,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWADDR" *) input wire [13:0] s_axi_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWVALID" *) input wire s_axi_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI AWREADY" *) output wire s_axi_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WDATA" *) input wire [31:0] s_axi_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WSTRB" *) input wire [3:0] s_axi_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WVALID" *) input wire s_axi_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI WREADY" *) output wire s_axi_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BRESP" *) output reg [1:0] s_axi_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BVALID" *) output reg s_axi_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI BREADY" *) input wire s_axi_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARADDR" *) input wire [13:0] s_axi_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARVALID" *) input wire s_axi_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI ARREADY" *) output wire s_axi_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RDATA" *) output reg [31:0] s_axi_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RRESP" *) output reg [1:0] s_axi_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RVALID" *) output reg s_axi_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 S_AXI RREADY" *) input wire s_axi_rready,
    (* X_INTERFACE_PARAMETER = "SENSITIVITY LEVEL_HIGH, PortWidth 1" *)
    (* X_INTERFACE_INFO = "xilinx.com:signal:interrupt:1.0 irq INTERRUPT" *)
    output reg irq,
    (* X_INTERFACE_PARAMETER = "PROTOCOL AXI3, DATA_WIDTH 64, ADDR_WIDTH 32, ID_WIDTH 1, READ_WRITE_MODE READ_WRITE" *)
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWID" *) output wire [0:0] m_axi_dma_awid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWADDR" *) output wire [31:0] m_axi_dma_awaddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWLEN" *) output wire [3:0] m_axi_dma_awlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWSIZE" *) output wire [2:0] m_axi_dma_awsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWBURST" *) output wire [1:0] m_axi_dma_awburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWLOCK" *) output wire [1:0] m_axi_dma_awlock,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWCACHE" *) output wire [3:0] m_axi_dma_awcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWPROT" *) output wire [2:0] m_axi_dma_awprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWQOS" *) output wire [3:0] m_axi_dma_awqos,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWVALID" *) output wire m_axi_dma_awvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA AWREADY" *) input wire m_axi_dma_awready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA WID" *) output wire [0:0] m_axi_dma_wid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA WDATA" *) output wire [63:0] m_axi_dma_wdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA WSTRB" *) output wire [7:0] m_axi_dma_wstrb,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA WLAST" *) output wire m_axi_dma_wlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA WVALID" *) output wire m_axi_dma_wvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA WREADY" *) input wire m_axi_dma_wready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA BID" *) input wire [0:0] m_axi_dma_bid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA BRESP" *) input wire [1:0] m_axi_dma_bresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA BVALID" *) input wire m_axi_dma_bvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA BREADY" *) output wire m_axi_dma_bready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARID" *) output wire [0:0] m_axi_dma_arid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARADDR" *) output wire [31:0] m_axi_dma_araddr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARLEN" *) output wire [3:0] m_axi_dma_arlen,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARSIZE" *) output wire [2:0] m_axi_dma_arsize,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARBURST" *) output wire [1:0] m_axi_dma_arburst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARLOCK" *) output wire [1:0] m_axi_dma_arlock,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARCACHE" *) output wire [3:0] m_axi_dma_arcache,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARPROT" *) output wire [2:0] m_axi_dma_arprot,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARQOS" *) output wire [3:0] m_axi_dma_arqos,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARVALID" *) output wire m_axi_dma_arvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA ARREADY" *) input wire m_axi_dma_arready,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA RID" *) input wire [0:0] m_axi_dma_rid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA RDATA" *) input wire [63:0] m_axi_dma_rdata,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA RRESP" *) input wire [1:0] m_axi_dma_rresp,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA RLAST" *) input wire m_axi_dma_rlast,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA RVALID" *) input wire m_axi_dma_rvalid,
    (* X_INTERFACE_INFO = "xilinx.com:interface:aximm:1.0 M_AXI_DMA RREADY" *) output wire m_axi_dma_rready,
    // verilog_format: on
    input wire sec_entropy_valid,
    sec_entropy_error,
    input wire [255:0] sec_entropy_word,
    output wire sec_entropy_ready,
    input wire [257:0] ccm_aes_request,
    output wire [130:0] ccm_aes_reply,
    output wire  sec_tx_job_src,
    input wire  sec_tx_job_ready_src,
    input wire  sec_tx_job_reject_src,
    input wire  sec_tx_cached_src,
    input wire  sec_tx_cache_slot_src,
    output wire [63:0] sec_tx_id_src,
    output wire [95:0] sec_tx_ref_src,
    output wire [10:0] sec_tx_length_src,
    output wire  sec_tx_byte_valid_src,
    output wire  sec_tx_byte_last_src,
    output wire [7:0] sec_tx_byte_data_src,
    input wire  sec_tx_byte_ready_src,
    input wire  sec_tx_result_valid_src,
    input wire  sec_tx_result_failed_src,
    output wire  sec_tx_result_ack_src,
    output wire  sec_tx_read_src,
    output wire [10:0] sec_tx_read_index_src,
    input wire  sec_tx_read_ready_src,
    input wire  sec_tx_read_valid_src,
    input wire [7:0] sec_tx_read_data_src,
    output wire  sec_tx_read_accept_src,
    output wire  sec_tx_access_settled_src,
    input wire l_clk,
    source_resetn,
    clock_fault_cpu,
    input wire [63:0] now_src,
    epoch_src,
    base_src,
    input wire [31:0] now32_src,
    abs_now32_src,
    base32_src,
    input wire sample_valid_src,
    output wire fastlock_select_owned,
    output wire [2:0] fastlock_select_slot,
    input wire rx_fast_exclusive_cpu,
    input wire rx_ft1_a2_16_cpu,
    input wire rx_ft2_link_cpu,
    rx_ft2_link_src,
    rx_ft2_pilot4_src,
    input wire [23:0] rx_ft2_lid_cpu,
    input wire [31:0] rx_ft2_last32_src,
    input wire [1:0] rx_link_rate_cpu,
    rx_link_rate_src,
    output wire rx_fast_permit_cpu,
    output wire rx_reconfig_permit_cpu,
    output wire rx_timed_change_src,
    output wire [1:0] rx_timed_target_src,
    input wire rx_timed_legal_cpu,
    input wire rx_timed_legal_src,
    input wire rx_timed_ready_src,
    output wire rx_timed_change_cpu,
    output wire [1:0] rx_timed_target_cpu,
    input wire epoch_valid_src,
    input wire rx_phy_ready_src,
    input wire [15:0] rx_capacity_drops_src,
    output wire reservation_enable_src,
    output wire [720:0] rx_lmac_security_src,
    output wire  rx_lmac_destroy_src,
    output wire  rx_reply_groups_drained_src,
    input wire  rx_groups_drained_src,
    input wire  rx_processing_drained_src,
    input wire  rx_processing_quiet_queue,
    input wire rx_secure_drained_src,
    rx_mic_blocked_src,
    output wire rx_erase_write_src,
    output wire [(LONG_TX ? 14 : 11):0] rx_erase_address_src,
    output wire [103:0] rx_candidate_meta_src,
    input wire [103:0] rx_candidate_restore_src,
    output wire rx_retained_schedule_queue,
    input wire [2:0] rx_active_slot_queue,
    output wire  rx_switch_request_queue,
    output wire  rx_switch_idle_queue,
    output reg [2:0] rx_switch_slot_queue,
    input wire  rx_switch_accept_queue,
    input wire  rx_context_drained_source,
    input wire [63:0] rx_event_epoch_queue,
    input wire [63:0] rx_event_end_queue,
    output reg  rx_slot_request_cpu,
    output reg [2:0] rx_slot_op_cpu,
    output reg  rx_slot_index_cpu,
    output reg [31:0] rx_slot_generation_cpu,
    input wire  rx_slot_ack_cpu,
    input wire [1:0] rx_slot_code_cpu,
    output wire  rx_slot_read_cpu,
    output wire [8:0] rx_slot_addr_cpu,
    input wire [31:0] rx_slot_data_cpu,
    input wire [767:0] rx_slot_snapshot_cpu,
    input wire [1:0] rx_slot_held_src,
    input wire [1:0] rx_slot_exhausted_src,
    input wire [31:0] rx_slot_generation0_src,
    input wire [31:0] rx_slot_generation1_src,
    input wire  rx_slot_published_src,
    input wire  rx_slot_published_index_src,
    input wire  rx_slot_oldest_src,
    output wire  rx_reserve_request_src,
    output wire [63:0] rx_lmac_event_end_src,
    output wire [3:0] rx_reserve_token_src,
    output wire [1:0] rx_reserve_mask_src,
    input wire  rx_reserve_ready_src,
    input wire  rx_reserve_done_src,
    input wire [3:0] rx_credit_token_queue,
    input wire [3:0] rx_credit_token_src,
    input wire [1:0] rx_credit_mask_src,
    input wire [1:0] rx_reservation_ok_src,
    output wire [1:0] rx_observation_retire_src,
    input wire  rx_retire_ready_src,
    input wire  rx_retire_done_src,
    input wire [1:0] rx_retire_code_src,
    output wire [3:0] rx_observation_token_src,
    output wire [31:0] rx_observation_window_open_src,
    output wire [31:0] rx_observation_window_close_src,
    input wire  rx_observation_self_src,
    output wire  rx_failure_valid_src,
    output wire  rx_failure_crc_src,
    output wire [63:0] rx_failure_anchor_src,
    output wire [23:0] rx_failure_terminal_low_src,
    output wire [19:0] rx_failure_info_src,
    input wire [1:0] rx_observation_valid_src,
    input wire [10:0] rx_observation_length0_src,
    input wire [10:0] rx_observation_length1_src,
    input wire [127:0] rx_observation0_src,
    input wire [127:0] rx_observation1_src,
    output wire  rx_freeze_src,
    output wire  rx_freeze_keep_window_src,
    output wire  rx_lmac_enable_src,
    output wire  rx_lmac_reset_src,
    output wire  rx_lmac_install_src,
    output wire  rx_lmac_initial_sn_src,
    output wire  rx_lmac_initial_nesn_src,
    output reg   rx_lmac_allow_src,
    output wire  rx_lmac_before_end_src,
    output wire [63:0] rx_lmac_connection_src,
    input wire  rx_lmac_ready_src,
    input wire  rx_lmac_quiet_src,
    input wire [175:0] rx_lmac_state_src,
    input wire [79:0] rx_lmac_counters_src,
    output wire  rx_lmac_bidirectional_src,
    output wire [6:0] rx_lmac_event_seed_src,
    output wire  rx_lmac_reserve_src,
    output wire  rx_lmac_seal_src,
    output wire  rx_lmac_prepare_src,
    output wire  rx_lmac_take_src,
    output wire [63:0] rx_lmac_frame_id_src,
    output wire [63:0] rx_lmac_take_id_src,
    output wire [38:0] rx_lmac_seal_counter_src,
    input wire  rx_lmac_reserve_accept_src,
    input wire  rx_lmac_reserve_reject_src,
    input wire  rx_lmac_reserve_sn_src,
    input wire [38:0] rx_lmac_reserve_counter_src,
    input wire  rx_lmac_seal_accept_src,
    input wire  rx_lmac_seal_reject_src,
    input wire  rx_lmac_prepare_accept_src,
    input wire  rx_lmac_prepare_reject_src,
    input wire  rx_lmac_take_accept_src,
    input wire  rx_lmac_take_reject_src,
    input wire  rx_lmac_current_valid_src,
    input wire  rx_lmac_current_sn_src,
    input wire  rx_lmac_lookahead_valid_src,
    input wire  rx_lmac_lookahead_sn_src,
    input wire  rx_lmac_expected_nesn_src,
    input wire [63:0] rx_lmac_current_id_src,
    input wire [63:0] rx_lmac_lookahead_id_src,
    input wire  rx_lmac_reply_commit_src,
    input wire  rx_lmac_reply_valid_src,
    input wire  rx_lmac_reply_nesn_src,
    input wire [63:0] rx_lmac_reply_id_src,
    output wire  rx_reply_bank_queue,
    output wire [1:0] rx_reply_prepared_queue,
    input wire  rx_reply_commit_src,
    input wire  rx_reply_bank_src,
    input wire  rx_reply_nesn_src,
    input wire [1:0] rx_reply_prepared_src,
    input wire [151:0] rx_reply_context_src,
    input wire  rx_lmac_ack_valid_src,
    input wire [63:0] rx_lmac_acked_id_src,
    output wire [3:0] rx_transport_publish_valid_src,
    output wire [23:0] rx_transport_publish_allow_src,
    input wire  rx_agg_hdr_valid_src,
    input wire [3:0] rx_agg_hdr_lanes_src,
    input wire [3:0] rx_agg_hdr_agree_lanes_src,
    input wire [3:0] rx_agg_hdr_within24_lanes_src,
    input wire [31:0] rx_agg_hdr_sync32_src,
    input wire [19:0] rx_agg_hdr_info_src,
    input wire  rx_agg_body_valid_src,
    input wire [3:0] rx_agg_body_ok_lanes_src,
    input wire [3:0] rx_agg_body_fail_lanes_src,
    input wire [3:0] rx_agg_body_trunc_lanes_src,
    input wire [31:0] rx_agg_body_sync32_src,
    input wire [19:0] rx_agg_body_info_src,
    input wire [23:0] rx_agg_body_sync_low_src,
    input wire [23:0] rx_agg_terminal_low_src,
    input wire dac_tick,
    tx_fence_src,
    other_take,
    output wire signed [15:0] dac_i,
    dac_q,
    output wire dac_active,
    dac_take,
    dac_last,
    output wire [16:0] dac_index
);

  localparam [31:0] CONTEXT_MAGIC=32'h32434c53, FRAME_MAGIC=32'h32464c53,
    EVENT_MAGIC=32'h32454c53, CONTROL_MAGIC=32'h324b4c53, SECURITY_MAGIC=32'h32534c53;
  function mod_le32(input [31:0] a, b);
    reg signed [31:0] delta;
    begin
      delta = a - b;
      mod_le32 = delta <= 0;
    end
  endfunction

  localparam SEC_SUBSYSTEM = SECURITY_DATAPATH && CONTEXT_COUNT == 8 && PS_RETAINED_SCHEDULE;
  localparam SECURITY_ENABLED = SEC_SUBSYSTEM;
  localparam TIMED_PHY = TIMED_PHY_ENABLE && SEC_SUBSYSTEM && FT2_LINK && MULTIRATE_LINK && MULTIRATE_RX &&
      RX_RESERVATIONS && RX_LMAC && TX_LMAC;
  localparam [31:0] SLIO_CAP_SEC_SUBSYSTEM = 32'h00040000;
  localparam [31:0] SLIO_CAP_IRQ = 32'h00100000;
  localparam [31:0] SLIO_CAP_DMA_OBJECTS = 32'h00000002;
  localparam [13:0] SLIO_REG_IRQ_MASK = 14'h058, SLIO_REG_IRQ_PENDING = 14'h05c,
      SLIO_REG_IRQ = 14'h078, SLIO_REG_IRQ_CLEAR = 14'h07c;
  // AW and W may arrive in either order. One outstanding read and write.
  reg aw_valid, w_valid;
  reg [13:0] aw;
  reg [31:0] wd;
  reg wd_nonzero;
  reg [3:0] strobes;
  wire sec_write_address = SEC_SUBSYSTEM && aw[13:9] == 5'd2;
  wire sec_read_address = SEC_SUBSYSTEM && s_axi_araddr[13:9] == 5'd2;
  wire sec_write = sec_write_address && aw_valid && w_valid && !s_axi_bvalid;
  wire write = aw_valid && w_valid && !s_axi_bvalid && !sec_write_address;
  wire sec_bvalid, sec_arready, sec_rvalid, sec_command_done;
  wire [1:0] sec_bresp, sec_rresp;
  wire [31:0] sec_rdata;
  reg sec_reading;
  wire word_write = write && (&strobes) && aw[1:0] == 0;
  assign s_axi_awready = !aw_valid && !s_axi_bvalid;
  assign s_axi_wready  = !w_valid && !s_axi_bvalid;
  reg  reading;
  wire start_stop;
  assign s_axi_arready = !reading && !sec_reading && !s_axi_rvalid &&
      (!sec_read_address || (sec_arready && !start_stop));
  wire read_start = s_axi_arvalid && s_axi_arready;
  reg  epoch_ready_src;
  always @(posedge l_clk) epoch_ready_src <= source_resetn && epoch_valid_src;
  localparam IDLE=0, HEADER_READ=1, HEADER_SAVE=2, DECODE=3, TIME_WAIT=4,
    TIME_COPY=5, EVENT_CHECK=6, FRAME_OFFER=7, OFFER_WAIT=8, BANK_LOAD=9,
    PAYLOAD_READ=10, PAYLOAD_SEND=11, PREPARE=12, BANK_WAIT=13,
    OWNER_PREPARE=14, OWNER_WAIT=15, CONTEXT_WAIT=16, RING_READ=19, RING_COPY=20, SLOT_ISSUE=21, SLOT_WAIT=22,
    SLOT_HEADER=23, SLOT_READ=24, SLOT_COPY=25, RETIRE_WAIT=26,
    PUBLISH_FIND=27,PUBLISH_WORD=28,CLEAR_WAIT=29, PUBLISH_NEXT=30,
    SLOT_FINAL=31, EVENT_PREP=32, PUBLISH_CTR=49, CTR_READ=50, CTR_COPY=51,
    EVENT_AES_FENCE=52, COMMAND_COMPLETE=53, TIME_CAPTURE=54, HEADER_GUARD=55;
  reg [5:0] state;
  reg [31:0] command_token, request_bytes, command_ack, time_token, time_ack;
  reg [3:0] code, command_result;
  reg invalid_event, missed_submit;
  wire [4:0] reject_reason = {
    invalid_event, invalid_event, missed_submit, invalid_event || missed_submit, missed_submit
  };
  reg [2:0] mode;
  reg bound, quarantined, clear_done;
  reg stop_config_clear, stop_busy;
  reg security_revoke, security_revoke_wait;
  reg owner_only_erase;
  reg [2:0] erase_target;
  reg erase_request;
  wire erase_complete, erase_active_cpu;
  wire session_destroy;
  reg [31:0] binding_phy;
  reg [3:0] word_index;
  wire [31:0] staging_q;
  reg [31:0] descriptor[0:9];
  always @(posedge s_axi_aclk)
    if (state == HEADER_SAVE && word_index == 0)
      descriptor[0] <= {
        8'h32,
        3'b010,
        ({staging_q[31:21], staging_q[15:0]} == {8'h32, 3'b010, 16'h4c53}) ?
                        staging_q[20:16] : 5'd0,
        16'h4c53
      };
  genvar field;
  generate
    for (field = 1; field < 10; field = field + 1) begin : header_field
      always @(posedge s_axi_aclk)
        if (state == HEADER_SAVE && word_index == field)
          descriptor[field] <= staging_q;
    end
  endgenerate
  wire [31:0] flags = descriptor[1], identity = descriptor[2];
  wire [7:0] opcode = flags[7:0];
  wire [2:0] ctx_slot = flags[2:0];
  wire control = descriptor[0] == CONTROL_MAGIC;
  wire dma_enable, dma_quiet, dma_drained, dma_axi_error, dma_cq_irq_ready, dma_mmio_error;
  wire dma_mmio_write = word_write && aw >= 14'h600 && aw <= 14'h62c;
  wire dma_mmio_read = s_axi_araddr >= 14'h600 && s_axi_araddr <= 14'h62c;
  wire [31:0] dma_mmio_rdata;
  wire dma_stage_write;
  wire [9:0] dma_stage_addr;
  wire [31:0] dma_stage_data, dma_sequence_id, dma_request_bytes;
  wire [2:0] dma_transport_op;
  wire dma_transport_request, dma_transport_ready;
  reg [2:0] dma_active_op;
  wire dma_slot_index;
  wire [15:0] dma_slot_generation;
  wire dma_response_read;
  wire [9:0] dma_response_addr;
  // When disabled, DMA can only own the port through outstanding work.
  wire dma_port_owned = dma_enable || !dma_drained;
  wire dma_transport_done = dma_active_op != 0 &&
      (state == COMMAND_COMPLETE || (state == TIME_COPY && word_index == 9));
  // Only TIME and END_SESSION own the transport while HP1 is disabled.
  wire end_request = word_write && aw == 14'h088 && wd_nonzero;
  wire time_request = word_write && aw == 14'h080 && wd_nonzero;
  wire retired_write = |aw[13:12] || aw == 14'h060 || aw == 14'h064 ||
      aw == 14'h068 || aw == 14'h0dc;
  wire schedule_write = word_write && aw == 14'h2a0;
  wire busy_port = state != IDLE;
  wire mode_lmac = RX_LMAC && mode >= 4;
  wire mode_bidir = TX_LMAC && mode == 5;
  (* ram_style="block" *) reg [31:0] response[0:511];
  reg [31:0] response_q;
  reg extended_frame;
  reg [10:0] byte_index;
  wire [9:0] stage_addr=(state==HEADER_READ) ? {6'd0,word_index} :
    (extended_frame ? 10'd5 : 10'd4)+{1'b0,byte_index[10:2]};
  sle_io_staging_ram staging_ram (
      .clk(s_axi_aclk),
      .we({4{dma_stage_write}}),
      .waddr(dma_stage_addr),
      .wdata(dma_stage_data),
      .raddr(stage_addr),
      .rdata(staging_q)
  );
  always @(posedge s_axi_aclk)
    if (dma_response_read)
      response_q <= response[dma_response_addr[8:0]];

  // Immutable request toggle returns one coherent source-clock snapshot.
  reg snap_request, snap_ack;
  (* ASYNC_REG="TRUE" *) reg [1:0] snap_req_sync, snap_ack_sync, epoch_sync, quiet_sync;
  reg [63:0] snap_now, snap_epoch, snap_base;
  reg [31:0] snap_relative;
  reg [15:0] snap_drops;
  reg [ 3:0] snap_flags;
  (* keep = "true" *) reg [63:0] snap_now_cpu, snap_epoch_cpu, snap_base_cpu;
  (* keep = "true" *) reg [31:0] snap_relative_cpu;
  (* keep = "true" *) reg [15:0] snap_drops_cpu;
  (* keep = "true" *) reg [3:0] snap_flags_cpu;
  (* max_fanout = 64 *) wire capture_time = state == TIME_WAIT && snap_ack_sync[1] == snap_request;
  always @(posedge s_axi_aclk) begin
    // The observer exports the absolute pair counter and its low 32 bits.
    // STOP's clock-fault fallback uses zero until the first TIME capture.
    if (!s_axi_aresetn) snap_now_cpu[31:0] <= 0;
    else if (capture_time) snap_now_cpu[31:0] <= snap_now[31:0];
    if (capture_time) begin
      snap_now_cpu[63:32] <= snap_now[63:32];
      snap_epoch_cpu <= snap_epoch;
      snap_base_cpu <= snap_base;
      snap_relative_cpu <= snap_relative;
      snap_drops_cpu <= snap_drops;
      snap_flags_cpu <= snap_flags;
    end
  end
  reg source_quiet;
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      snap_req_sync <= 0;
      snap_ack <= 0;
    end else begin
      snap_req_sync <= {snap_req_sync[0], snap_request};
      if (snap_req_sync[1] != snap_ack) snap_ack <= snap_req_sync[1];
    end
  (* max_fanout = 64 *) wire capture_time_src = snap_req_sync[1] != snap_ack;
  always @(posedge l_clk)
    if (capture_time_src) begin
      snap_now <= now_src;
      snap_base <= base_src;
      snap_epoch <= epoch_src;
      snap_relative <= now32_src;
      snap_drops <= rx_capacity_drops_src;
      snap_flags <= {(&now_src), epoch_valid_src, 1'b0, sample_valid_src};
    end

  // Public slot configuration is independent of the retained execution banks.
  reg [7:0] context_valid, owner_slots;
  reg [15:0] max_tx_wire[0:CONTEXT_COUNT-1];
  reg [15:0] slot_conn[0:CONTEXT_COUNT-1], context_tag[0:CONTEXT_COUNT-1];
  reg [23:0] slot_lid[0:CONTEXT_COUNT-1];
  reg [CONTEXT_COUNT-1:0] slot_broadcast;
  reg [31:0] slot_crc[0:CONTEXT_COUNT-1], slot_timing[0:CONTEXT_COUNT-1];
  reg [1:0] slot_crc_mode[0:CONTEXT_COUNT-1];
  reg [1:0] slot_initial [0:CONTEXT_COUNT-1];
  reg [2:0] active_slot, target;
  reg schedule_pending, schedule_rejected, schedule_bound;
  reg [7:0] active_slot_onehot;
  reg [15:0] active_conn16, active_max_tx_wire;
  reg [23:0] active_lid;
  reg [31:0] active_crc, timing;
  reg [31:0] reply_timing_cpu;
  reg [1:0] active_crc_mode, initial_bits;
  // Keep the live validity and privacy bits in the fence path. A slot revoked
  // this edge must disappear from admission without waiting for a view refresh.
  wire active_context_valid = |(context_valid & active_slot_onehot);
  // A1 slots keep their public identity without installing an A2 RX owner.
  wire a1_without_owner = MULTIRATE_LINK && mode_bidir;
  wire active_owner_context = active_context_valid &&
                              !(a1_without_owner && active_lid == 24'hffffff);
  wire target_owner_context = context_valid[target] &&
                              !(a1_without_owner && slot_broadcast[target]);
  task select_active_slot(input [2:0] slot);
    begin
      active_slot <= slot;
      active_slot_onehot <= 8'b1 << slot;
      active_conn16 <= slot_conn[slot];
      active_lid <= slot_lid[slot];
      active_crc <= slot_crc[slot];
      timing <= slot_timing[slot];
      reply_timing_cpu <= slot_timing[slot];
      initial_bits <= slot_initial[slot];
      active_crc_mode <= slot_crc_mode[slot];
      active_max_tx_wire <= max_tx_wire[slot];
    end
  endtask
  reg owner_clear;
  wire owner_destroy, owner_failed, owner_hold, owner_ready, owner_enable, owner_reset, owner_install, owner_fence;
  wire [63:0] owner_conn, owner_epoch;
  wire owner_sn, owner_nesn;
  wire transfer_pending, transfer_ready, transfer_done, transfer_granted, transfer_closed;
  localparam RESIDENT = PS_RETAINED_SCHEDULE && SECURITY_ENABLED && CONTEXT_COUNT > 1;
  reg resident_session;
  reg restore_keys;
  wire transfer_cancelled;
  (* ASYNC_REG="TRUE" *) reg [1:0] switch_stop_sync;
  wire cancel_switch_src = RESIDENT && switch_stop_sync[1];
  wire resident_mode = RESIDENT && mode_bidir && resident_session;
  always @(posedge s_axi_aclk)
    if (!s_axi_aresetn || !bound || stop_config_clear) resident_session <= 0;
    else if (SEC_SUBSYSTEM && mode_bidir) resident_session <= 1;
  wire select_keys, keys_ready;
  wire [2:0] key_slot;
  wire [720:0] private_context, incoming_security, owner_security;
  wire [63:0] incoming_connection;
  wire schedule_bind, schedule_complete;
  wire send_switch = schedule_bind && transfer_ready && (!RESIDENT || key_slot == target);
  wire [2:0] selected_slot, destination;
  wire [63:0] switched_conn;
  wire switch_bound;
  reg reset_schedule;
  reg target_captured, switch_install;
  wire owner_switch_pending;
  reg [1:0] switched_initial;
  (* ASYNC_REG="TRUE" *) reg [1:0] erase_sync, erase_return;
  reg erase_ack, source_wiping;
  // Scrub both complete ciphertext banks before acknowledging the slot.
  localparam ERASE_BITS = LONG_TX ? 12 : 9;
  reg [ERASE_BITS+2:0] source_cursor;
  wire erase_active_src = rx_erase_write_src && source_cursor[ERASE_BITS+2:ERASE_BITS] == rx_active_slot_queue;
  assign rx_erase_write_src = RESIDENT && source_wiping;
  assign rx_erase_address_src = source_cursor;
  assign erase_active_cpu = security_revoke && active_slot_onehot[erase_target];
  wire start_source_wipe = erase_sync[1] != erase_ack && rx_groups_drained_src &&
      rx_context_drained_source;
  always @(posedge l_clk or negedge source_resetn) begin
    if (!source_resetn) begin
      erase_sync <= 0;
      erase_ack <= 0;
      source_wiping <= 0;
    end else begin
      erase_sync <= {erase_sync[0], erase_request};
      if (source_wiping) begin
        if (&source_cursor[ERASE_BITS-1:0]) begin
          source_wiping <= 0;
          erase_ack <= erase_sync[1];
        end
      end else if (start_source_wipe) source_wiping <= 1;
    end
  end
  always @(posedge l_clk)
    if (!source_resetn) source_cursor <= 0;
    else if (source_wiping) source_cursor <= source_cursor + 1'b1;
    else if (start_source_wipe) source_cursor <= {erase_target, {ERASE_BITS{1'b0}}};
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) erase_return <= 0;
    else erase_return <= {erase_return[0], erase_ack};
  end
  wire same_slot = rx_switch_slot_queue == rx_active_slot_queue;
  // The queue owns the switch edge. Only live binding fields must
  // follow it immediately. Retire the mailbox and restore TX metadata
  // from a registered acceptance while the producer remains fenced.
  reg switch_accepted;
  always @(posedge l_clk) switch_accepted <= source_resetn && rx_switch_accept_queue;
  wire same_slot_apply = transfer_pending && target_captured && same_slot &&
      rx_switch_idle_queue && !switch_accepted;
  wire switch_apply = same_slot_apply || switch_accepted;
  reg owner_ready_src;
  reg bidir_cdc_cpu, resident_cdc_cpu, retained_base_cdc_cpu, retained_sched_cdc_cpu;
  always @(posedge l_clk)
    if (!source_resetn) owner_ready_src <= 0;
    else owner_ready_src <= rx_lmac_ready_src;
  always @(posedge s_axi_aclk)
    if (!s_axi_aresetn) begin
      bidir_cdc_cpu <= 0;
      resident_cdc_cpu <= 0;
      retained_base_cdc_cpu <= 0;
      retained_sched_cdc_cpu <= 0;
    end else begin
      bidir_cdc_cpu <= bound && mode_bidir;
      resident_cdc_cpu <= resident_mode;
      retained_base_cdc_cpu <= PS_RETAINED_SCHEDULE && bound && (mode == 3 || resident_mode);
      retained_sched_cdc_cpu <= PS_RETAINED_SCHEDULE && bound && schedule_pending;
    end
  reg switch_mailbox_reset_cpu;
  always @(posedge s_axi_aclk or negedge s_axi_aresetn)
    if (!s_axi_aresetn) switch_mailbox_reset_cpu <= 1;
    else switch_mailbox_reset_cpu <= !bound || reset_schedule;
  (* ASYNC_REG="TRUE" *) reg [1:0] retained_sync, retained_sched_sync, bidir_sync, resident_sync;
  // A retained CCM bank can be sealed while every RX and TX operation is idle.
  // Keep the strict empty-cache fence for BIND and teardown.
  wire retained_phy_quiet = MULTIRATE_RX && FT2_LINK && resident_sync[1] && rx_secure_drained_src;
  always @(posedge l_clk)
    source_quiet <= source_resetn && rx_reply_groups_drained_src &&
                    (rx_processing_quiet_queue || retained_phy_quiet);
  (* ASYNC_REG="TRUE" *)reg [1:0] quar_sync_src;
  reg [1:0] owner_disabled_d;
  reg [1:0] snap_initial;
  reg installed_src, owner_fault_src;
  (* ASYNC_REG="TRUE" *) reg [1:0] owner_ready_sync, owner_fault_sync;
  always @(posedge l_clk)
    if (!source_resetn) begin
      installed_src   <= 0;
      owner_fault_src <= 0;
    end else if (owner_reset || !owner_enable) begin
      installed_src   <= 0;
      owner_fault_src <= 0;
    end else if (switch_apply || owner_switch_pending) installed_src <= 0;
    else if (rx_lmac_ready_src) installed_src <= 1;
    else if(installed_src && !rx_freeze_src && !(RESIDENT && rx_mic_blocked_src) && !switch_install && !owner_fence && rx_lmac_quiet_src)
      owner_fault_src <= 1;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      owner_ready_sync <= 0;
      owner_fault_sync <= 0;
    end else begin
      owner_ready_sync <= {owner_ready_sync[0], owner_ready_src};
      owner_fault_sync <= {owner_fault_sync[0], owner_fault_src};
    end
  end
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      switch_stop_sync <= 0;
      resident_sync <= 0;
      retained_sync <= 0;
      retained_sched_sync <= 0;
      bidir_sync <= 0;
      quar_sync_src <= 0;
    end else begin
      switch_stop_sync <= {switch_stop_sync[0], stop_busy};
      resident_sync <= {resident_sync[0], resident_cdc_cpu};
      retained_sync <= {retained_sync[0], retained_base_cdc_cpu};
      retained_sched_sync <= {retained_sched_sync[0], retained_sched_cdc_cpu};
      quar_sync_src <= {quar_sync_src[0], quarantined};
      bidir_sync <= {bidir_sync[0], bidir_cdc_cpu};
    end
  always @(posedge l_clk)
    if (!source_resetn) begin
      target_captured <= 0;
      rx_switch_slot_queue <= 0;
      switch_install <= 0;
      owner_disabled_d <= 0;
    end else begin
      owner_disabled_d <= {owner_disabled_d[0], !owner_enable};
      if (!transfer_pending) target_captured <= 0;
      else if (!target_captured) begin
        rx_switch_slot_queue <= destination;
        target_captured <= 1;
      end
      if (switch_apply)
        switch_install <= RESIDENT && bidir_sync[1] ? |incoming_connection : owner_enable;
      else if (!owner_switch_pending && (rx_lmac_ready_src || (RESIDENT && rx_mic_blocked_src) ||
               !owner_enable || owner_reset || switched_conn == 0))
        switch_install <= 0;
    end
  always @(posedge l_clk) if (switch_apply) switched_initial <= snap_initial;
  assign rx_retained_schedule_queue = retained_sync[1] || (retained_sched_sync[1] && owner_disabled_d[1]);
  assign rx_switch_idle_queue = transfer_closed && rx_groups_drained_src && !cancel_switch_src;
  assign rx_switch_request_queue=transfer_pending && target_captured && !same_slot && rx_switch_idle_queue;
  reg [1:0] slot_frame, slot_acked, slot_released, needs_retire;
  reg [1:0] frame_valid, sealed_banks;
  reg event_live, event_terminal, event_released;
  wire tx_quiet;
  wire receipts_retired;
  wire schedule_drained;
  sle_io_context_dispatch dispatch (
      .clk(s_axi_aclk),
      .reset(!s_axi_aresetn || !bound || reset_schedule),
      .request(schedule_pending && !restore_keys),
      .target({1'b0, target}),
      .objects_drained(schedule_drained),
      .producer_drained(transfer_granted),
      .select_ready(!RESIDENT || keys_ready || key_slot == target),
      .installed(1'b1),
      .transfer_ready(transfer_ready && (!RESIDENT || key_slot == target)),
      .transfer_done(transfer_done),
      .clear_done(1'b1),
      .select_valid(select_keys),
      .bind_valid(schedule_bind),
      .destroy_valid(),
      .erase_idle(),
      .complete(schedule_complete),
      .selected(selected_slot)
  );
  sle_lmac_context_mailbox #(
      .REGISTER_BINDING_ACK(RESIDENT),
      .EXPORT_LIVE_SECURITY(0)
  ) switch_mailbox (
      .reset(switch_mailbox_reset_cpu),
      .control_clk(s_axi_aclk),
      .exec_clk(l_clk),
      .objects_drained(schedule_drained),
      .fence_request(schedule_pending && schedule_drained),
      .take_drained(rx_context_drained_source && rx_reply_groups_drained_src && (!resident_sync[1] || rx_secure_drained_src)),
      .take_closed(transfer_closed),
      .take_granted(transfer_granted),
      .send(schedule_bind && (!RESIDENT || key_slot == target)),
      .destroy(1'b0),
      .destroy_pending(),
      .slot(selected_slot),
      .connection({
        48'd0,
        (context_valid[selected_slot] &&
                   !(a1_without_owner && slot_broadcast[selected_slot])) ?
                   slot_conn[selected_slot] : 16'd0
      }),
      .security(private_context[720] ? private_context : 721'd0),
      .ready(transfer_ready),
      .done(transfer_done),
      .pending(transfer_pending),
      .destination(destination),
      .apply(switch_apply),
      .binding_matches(!resident_sync[1] ||
        (!owner_switch_pending && rx_active_slot_queue==destination && owner_conn==incoming_connection &&
         rx_lmac_security_src[720]==incoming_security[720] &&
         (!incoming_security[720] || rx_lmac_security_src[559:464]==incoming_security[559:464]))),
      .cancel_exec(cancel_switch_src && !switch_accepted),
      .cancelled(transfer_cancelled),
      .bound(switch_bound),
      .live_connection(switched_conn),
      .incoming_connection(incoming_connection),
      .incoming_security(incoming_security),
      .live_security()
  );
  wire stop_inhibit;
  wire sec_commit_valid, sec_commit_ready, sec_leaf_valid, sec_leaf_ready;
  wire [2:0] sec_commit_slot, sec_revoke_slot;
  wire [127:0] sec_commit_key;
  wire [63:0] sec_commit_iv, sec_commit_handle, sec_commit_binding;
  wire [38:0] sec_commit_rx_counter, sec_commit_tx_counter;
  wire sec_commit_tx_direction;
  wire [7:0] sec_revoking, sec_admission_fence;
  wire sec_revoke_valid, sec_revoke_all, sec_stop_done, sec_aes_idle, sec_initial_ready;
  wire sec_global_issue, sec_slot_issue, sec_context_duplicate, sec_scope_bound;
  wire [2:0] sec_slot_clear_target;
  wire sec_active_accept = sec_leaf_valid && sec_leaf_ready && active_slot_onehot[sec_commit_slot];
  // Select the registered mask with the live slot after a switch. A
  // failing active owner and the STOP write edge still veto immediately.
  wire sec_privacy_fence = (|(sec_admission_fence & active_slot_onehot)) ||
      (SEC_SUBSYSTEM && owner_failed);
  wire private_installed, private_enabled, private_busy, private_command_busy;

  wire [2:0] private_slot = key_slot;
  reg [7:0] protected_context;
  wire active_protected_context = |(protected_context & active_slot_onehot);
  wire private_write = write && aw[13:12] == 3;
  wire crypto_tx_idle, held_security_start;
  sle_io_rx_owner #(
      .RESIDENT(RESIDENT),
      .DIRECT_SECURITY_HOLD(1),
      .SECURITY(SECURITY_ENABLED)
  ) rx_owner (
      .erase_cpu(erase_active_cpu),
      .erase_src(erase_active_src),
      .switch_cpu(schedule_complete && RESIDENT && mode_bidir && !transfer_cancelled),
      .switch_installed_cpu(target_owner_context),
      .switch_secure_cpu(private_context[720]),
      .switch_connection_cpu({48'd0, slot_conn[target]}),
      .switch_src(switch_apply && RESIDENT && bidir_sync[1]),
      .switch_pending_src(owner_switch_pending),
      .switch_security_src(incoming_security),
      .switch_connection_src(incoming_connection),
      .switch_epoch_src(epoch_src),
      .cpu_clk(s_axi_aclk),
      .cpu_resetn(s_axi_aresetn),
      .context_valid_cpu(bound && mode_lmac && !(resident_mode && schedule_pending) && active_owner_context),
      .clear_cpu(owner_clear),
      .connection_cpu({48'd0, active_conn16}),
      .epoch_cpu(snap_epoch_cpu),
      .initial_sn_cpu(initial_bits[0]),
      .initial_nesn_cpu(initial_bits[1]),
      .retain_start_cpu(held_security_start),
      .plain_seed_cpu(SEC_SUBSYSTEM && state == CONTEXT_WAIT && request_bytes == 40 ?
                      {descriptor[6][6:0], descriptor[9], descriptor[6][13:7], descriptor[8]} :
                      78'd0),
      .security_cpu(private_context),
      .hold_cpu(owner_hold),
      .ready_cpu(owner_ready),
      .failed_cpu(owner_failed),
      .source_clk(l_clk),
      .source_resetn(source_resetn),
      .source_counters(rx_lmac_counters_src),
      .source_tx_pending(rx_lmac_current_valid_src),
      .source_quiet(rx_lmac_quiet_src && rx_context_drained_source),
      .source_closed(!reservation_enable_src),
      .source_ready(rx_lmac_ready_src),
      .source_frozen(rx_freeze_src),
      .enable_src(owner_enable),
      .reset_src(owner_reset),
      .install_src(owner_install),
      .connection_src(owner_conn),
      .epoch_src(owner_epoch),
      .initial_sn_src(owner_sn),
      .initial_nesn_src(owner_nesn),
      .security_src(owner_security),
      .destroy_src(owner_destroy),
      .fence_src(owner_fence),
      .bidirectional_cpu(mode_bidir),
      .bidirectional_src(),
      .context_request(),
      .context_request_ready(1'b0),
      .context_op(),
      .context_bundle(),
      .context_ack_valid(1'b0),
      .context_ack_ready(),
      .context_ack_error(2'd0)
  );
  // An issued CCM job returns its terminal ACK from the queue, even if
  // quarantine stopped the CPU byte stream before the last plaintext byte.
  assign rx_lmac_destroy_src = owner_destroy || (SECURITY_ENABLED && quar_sync_src[1]);
  // Prefetch just the live identity with the destination, before requesting
  // the queue switch. Its first post-accept check sees the new connection
  // and security epoch even though the mailbox applies one edge later.
  // Reservation, install and key use remain fenced until binding_matches.
  reg [15:0] next_connection_src;
  reg [63:0] next_security_epoch_src;
  reg next_secure_src;
  always @(posedge l_clk)
    if (transfer_pending && !target_captured) begin
      next_connection_src <= incoming_connection[15:0];
      next_security_epoch_src <= incoming_security[687:624];
      next_secure_src <= incoming_security[720];
    end
  wire forwarding_identity = RESIDENT && bidir_sync[1] && switch_accepted;
  wire live_secure = forwarding_identity ? next_secure_src : owner_security[720];
  wire [63:0] live_security_epoch = forwarding_identity ? next_security_epoch_src :
      owner_security[687:624];
  // Both CCM directions use the same captured key and IV.
  assign rx_lmac_security_src = SEC_SUBSYSTEM ?
      {live_secure, owner_security[719:688], live_security_epoch, owner_security[623:384],
       {2{owner_security[319:256]}}, {2{owner_security[127:0]}}} : owner_security;
  assign rx_lmac_enable_src = forwarding_identity ? |next_connection_src : owner_enable;
  assign rx_lmac_reset_src = owner_reset;
  assign rx_lmac_install_src = owner_install || (!owner_switch_pending && switch_install &&
      |switched_conn && !rx_lmac_ready_src && !(RESIDENT && rx_mic_blocked_src));
  assign rx_lmac_initial_sn_src = switch_install ? switched_initial[0] : owner_sn;
  assign rx_lmac_initial_nesn_src = switch_install ? switched_initial[1] : owner_nesn;
  assign rx_lmac_connection_src = forwarding_identity ? {48'd0, next_connection_src} :
      switch_bound && switched_conn[15:0] != 0 && !owner_install && !(RESIDENT && bidir_sync[1]) ?
      switched_conn : owner_conn;
  assign rx_lmac_bidirectional_src = bidir_sync[1];
  wire before_event_end;
  if (SECURITY_ENABLED) begin : deadline
    // The coordinator holds the deadline from before the reservation request. Within
    // that live epoch the sample index advances by zero or one per l_clk.
    // Distinguish a held last sample from the edge advancing past it without
    // putting a 32-bit subtract in front of the CCM/owner commit path.
    wire signed [31:0] remaining = $signed(rx_event_end_queue[31:0] - now32_src);
    reg before_last, on_last, prior_lsb;
    always @(posedge l_clk) begin
      before_last <= remaining > 32'sd1;
      on_last <= remaining == 32'sd1;
      prior_lsb <= now32_src[0];
    end
    assign before_event_end = before_last || (on_last && now32_src[0] == prior_lsb);
  end else assign before_event_end = mod_le32(now32_src, rx_event_end_queue[31:0] - 1'b1);
  // Owner identity settles before the coordinator opens reservation admission.
  // The receiver applies live health, freeze and the exact deadline locally.
  always @(posedge l_clk)
    rx_lmac_allow_src <= source_resetn && owner_enable &&
        owner_epoch[15:0] == rx_event_epoch_queue[15:0];
  assign rx_lmac_before_end_src = before_event_end;


  reg [2:0] action;
  reg [15:0] event_tag, event_epoch;
  reg [31:0] event_base, win_open, win_last, event_end, target_time, accepted;
  (* keep = "true" *)reg [31:0] prepared_at;
  reg [31:0] prepare_limit;
  (* use_dsp="yes" *) wire [31:0] open_relative,last_relative,end_relative,target_relative,guarded_submit_sum,prepare_deadline,prepare_slack;
  assign open_relative = descriptor[4] - snap_base_cpu[31:0];
  assign last_relative = descriptor[5] - snap_base_cpu[31:0];
  assign end_relative = descriptor[8] - snap_base_cpu[31:0];
  assign target_relative = descriptor[6] - snap_base_cpu[31:0];
  assign guarded_submit_sum = descriptor[7] + {16'd0, descriptor[9][15:0]};
  reg [31:0] guarded_submit;
  always @(posedge s_axi_aclk) if (state == HEADER_GUARD) guarded_submit <= guarded_submit_sum;
  assign prepare_deadline=(flags[5:3]==2 || flags[5:3]==3 ? descriptor[4] : descriptor[6])-{16'd0,descriptor[9][15:0]};
  assign prepare_slack = prepare_limit - prepared_at;
  reg [31:0] origin_relative;
  reg [15:0] pre;
  reg [6:0] rx_seed, tx_seed;
  reg [6:0] event_options;
  reg primary_bank, lookahead, loading_event, second_bank;
  reg load_bank;
  reg [15:0] bank_tag[0:1];
  reg [19:0] bank_info[0:1];
  reg [10:0] bank_len[0:1], bank_wire_len[0:1];
  reg [1:0] bank_secure;
  reg [1:0] bank_security_start;
  reg [2:0] bank_flags[0:1];
  reg [6:0] bank_seed[0:1];
  reg [1:0] bank_nesn, bank_sn;
  reg [31:0] bank_generation[0:1];
  reg [12:0] mirror_cursor;
  reg mirror_wiping, mirror_all;
  reg [1:0] physical_valid;
  reg [2:0] physical_slot[0:1];
  reg [15:0] physical_tag[0:1];
  reg [31:0] physical_generation[0:1];
  reg [6:0] physical_seed[0:1];
  wire event_whitening;
  wire physical_hit = physical_valid[load_bank] && (!RESIDENT ||
       (physical_slot[load_bank]==active_slot && physical_tag[load_bank]==bank_tag[load_bank] &&
        physical_generation[load_bank]==bank_generation[load_bank] &&
        (event_whitening || physical_seed[load_bank]==tx_seed)));
  wire [195:0] frame_record, restored_frames;
  reg [7:0] frame_initialized;
  wire save_frames = RESIDENT && schedule_bind && transfer_ready && !active_slot_onehot[target];
  for (genvar b = 0; b < 2; b = b + 1) begin : pack_frame
    assign frame_record[98*b+:98] = {
      bank_security_start[b],
      frame_valid[b],
      sealed_banks[b],
      bank_tag[b],
      bank_len[b],
      bank_info[b],
      bank_flags[b],
      bank_secure[b],
      bank_seed[b],
      bank_sn[b],
      bank_nesn[b],
      bank_generation[b],
      active_slot
    };
  end
  if (RESIDENT) begin : frame_directory
    (* ram_style="block" *) reg [195:0] rows[0:CONTEXT_COUNT-1];
    reg [195:0] incoming;
    wire clear_row = mirror_wiping && mirror_cursor[9:0] == 0;
    wire [2:0] write_slot = clear_row ? mirror_cursor[12:10] : active_slot;
    always @(posedge s_axi_aclk) begin
      if (clear_row || save_frames) rows[write_slot] <= clear_row ? 196'd0 : frame_record;
      if (save_frames && !clear_row) incoming <= rows[target];
      if (!s_axi_aresetn || !bound || stop_config_clear) frame_initialized <= 0;
      else if (security_revoke) frame_initialized[erase_target] <= 0;
      else if (save_frames) frame_initialized[active_slot] <= 1;
    end
    assign restored_frames = frame_initialized[target] ? incoming : 196'd0;
  end else assign restored_frames = 0;
  wire [10:0] plain_length = bank_len[load_bank];
  wire secure_offer = SECURITY_ENABLED && bank_secure[load_bank];
  wire [10:0] length = bank_wire_len[load_bank];
  localparam SEAL_READ = 44, SEAL_SEND = 45, SEAL_WAIT = 46, CIPHER_READ = 47, CIPHER_CAPTURE = 48;
  wire secure_offer_ready, secure_offer_done, secure_offer_failed, secure_offer_sn, secure_offer_nesn;
  wire sec_byte_ready, sec_read_ready, sec_read_valid;
  wire [7:0] sec_read_data;
  wire byte_ready;
  reg [31:0] cipher_word;
  wire [7:0] cipher_byte = cipher_word[byte_index[1:0]*8+:8];
  wire connected = bank_flags[load_bank][0], empty_frame = bank_flags[load_bank][2];
  wire [19:0] raw_info = bank_info[load_bank];
  // White seed belongs to EVENT rather than FRAME. Retain the two immutable
  // payloads so preparation can be repeated with a new channel seed.
  (* ram_style="block" *) reg [31:0] payload[0:(RESIDENT ? 1024*CONTEXT_COUNT : 1024)-1];
  reg [31:0] payload_q;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn || (RESIDENT && session_destroy)) begin
      mirror_wiping <= RESIDENT;
      mirror_all <= 1;
      mirror_cursor <= 0;
    end else if (security_revoke) begin
      mirror_cursor <= {erase_target, 10'd0};
      mirror_wiping <= 1;
      mirror_all <= 0;
    end else if (mirror_wiping) begin
      mirror_cursor <= mirror_cursor + 1'b1;
      if (mirror_all ? &mirror_cursor : &mirror_cursor[9:0]) mirror_wiping <= 0;
    end
  end
  wire [12:0] payload_addr = {RESIDENT ? active_slot : 3'd0, load_bank, byte_index[10:2]};
  wire payload_store = state == PAYLOAD_SEND && byte_ready && !loading_event &&
      (secure_offer ? (&byte_index[1:0] || byte_index + 1'b1 == length) : byte_index[1:0] == 0);
  wire [12:0] payload_write_addr = mirror_wiping ? mirror_cursor : payload_addr;
  always @(posedge s_axi_aclk) begin
    if (mirror_wiping || payload_store)
      payload[payload_write_addr] <= mirror_wiping ? 32'd0 : secure_offer ? cipher_word : staging_q;
    payload_q <= mirror_wiping ? 0 : payload[payload_addr];
  end
  wire [31:0] payload_data = loading_event ? payload_q : staging_q;
  wire tx_owner_ready, tx_owner_done, tx_owner_failed, offered_sn, offered_nesn;
  wire [1:0] tx_held;
  // The last transmitted plaintext start may still await its peer ACK when
  // the RX key is installed. Its already sealed wire representation is retained.
  assign held_security_start =
      (frame_valid == 2'b01 && tx_held[0] && bank_security_start[0]) ||
      (frame_valid == 2'b10 && tx_held[1] && bank_security_start[1]);
  wire security_frames_ready = !(|frame_valid) || held_security_start;
  wire current_bank, snapshot_valid, snapshot_empty;
  wire [63:0] snapshot_frame;
  sle_io_tx_owner tx_owner (
      .switch_src(RESIDENT && switch_accepted),
      .candidate_meta(rx_candidate_meta_src[37:0]),
      .restored_meta(rx_candidate_restore_src[37:0]),
      .cpu_clk(s_axi_aclk),
      .cpu_resetn(s_axi_aresetn),
      .request_cpu((state == FRAME_OFFER && !stop_inhibit && !secure_offer) || state == OWNER_PREPARE),
      .preparing_cpu(state == OWNER_PREPARE),
      .empty_cpu(empty_frame),
      .bank_cpu(load_bank),
      .prepared_nesn_cpu(bank_nesn[load_bank]),
      .frame_cpu({48'd0, bank_tag[load_bank]}),
      .ready_cpu(tx_owner_ready),
      .done_cpu(tx_owner_done),
      .failed_cpu(tx_owner_failed),
      .sn_cpu(offered_sn),
      .nesn_cpu(offered_nesn),
      .hold_cpu(tx_held),
      .source_clk(l_clk),
      .source_resetn(source_resetn),
      .enable_src(rx_lmac_bidirectional_src),
      .reset_src(owner_reset || erase_active_src),
      .frozen_src(rx_freeze_src),
      .current_valid_src(rx_lmac_current_valid_src),
      .current_sn_src(rx_lmac_current_sn_src),
      .lookahead_valid_src(rx_lmac_lookahead_valid_src),
      .lookahead_sn_src(rx_lmac_lookahead_sn_src),
      .expected_nesn_src(rx_lmac_expected_nesn_src),
      .current_id_src({48'd0, rx_lmac_current_id_src[15:0]}),
      .lookahead_id_src({48'd0, rx_lmac_lookahead_id_src[15:0]}),
      .reserve_src(rx_lmac_reserve_src),
      .seal_src(rx_lmac_seal_src),
      .prepare_src(rx_lmac_prepare_src),
      .frame_src(rx_lmac_frame_id_src),
      .counter_src(rx_lmac_seal_counter_src),
      .reserve_accept_src(rx_lmac_reserve_accept_src),
      .reserve_reject_src(rx_lmac_reserve_reject_src),
      .reserve_sn_src(rx_lmac_reserve_sn_src),
      .reserve_counter_src(rx_lmac_reserve_counter_src),
      .seal_accept_src(rx_lmac_seal_accept_src),
      .seal_reject_src(rx_lmac_seal_reject_src),
      .prepare_accept_src(rx_lmac_prepare_accept_src),
      .prepare_reject_src(rx_lmac_prepare_reject_src),
      .current_bank_src(current_bank),
      .response_bank_src(rx_reply_bank_queue),
      .response_valid_src(rx_lmac_reply_valid_src),
      .response_id_src({48'd0, rx_lmac_reply_id_src[15:0]}),
      .snapshot_ready_src(),
      .snapshot_valid_src(snapshot_valid),
      .snapshot_empty_src(snapshot_empty),
      .snapshot_frame_src(snapshot_frame),
      .prepared_nesn_src(rx_reply_prepared_queue)
  );

  reg coord_start, coord_close, freeze, keep_window;
  wire instant_pending, instant_lock_slots, instant_ingress_fenced, instant_block_cpu, instant_first_event;
  wire instant_fence_src, instant_block_src, coord_binding_idle_src;
  wire fastlock_quiet, fastlock_ready, fastlock_owned, fastlock_irq_event;
  wire [31:0] fastlock_read_data;
  wire [ 7:0] instant_failed_slots;
  wire [31:0] instant_cutoff, instant_active_phy, instant_read_data;
  wire instant_irq_event;
  wire [63:0] instant_first_start;
  wire [31:0] instant_first_apply;
  wire coord_idle, coord_ready, coord_failed, coord_finished, frozen, drained, observe_src;
  (* max_fanout = 64 *)wire format_src;
  reg  observe_done;
  always @(posedge l_clk) observe_done <= source_resetn && observe_src;
  wire [1:0] coord_retire, coord_retire_code, retire_result_code;
  wire coord_retire_ready, coord_retire_done, retire_result_ready, retire_result_done;
  reg retire_toggle, retire_ack, retire_wait, retire_failed;
  reg [1:0] retire_mask;
  (* ASYNC_REG="TRUE" *) reg [1:0] retire_sync, retire_return;
  wire retire_issue = retire_sync[1] != retire_ack && !retire_wait && retire_result_ready;
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      retire_sync <= 0;
      retire_ack  <= 0;
    end else begin
      retire_sync <= {retire_sync[0], retire_toggle};
      if (retire_result_done) retire_ack <= retire_sync[1];
    end
  always @(posedge l_clk)
    if (!source_resetn) begin
      retire_wait   <= 0;
      retire_failed <= 0;
    end else begin
      if (retire_issue) retire_wait <= 1;
      if (retire_result_done) begin
        retire_wait   <= 0;
        retire_failed <= retire_result_code != 0;
      end
    end
  // The Transport queue consumes retirement directly on l_clk. Return completion
  // only after both its observation and its reservation have disappeared.
  reg [1:0] retire_check;
  always @(posedge l_clk)
    if (!source_resetn) retire_check <= 0;
    else if (|rx_observation_retire_src) retire_check <= rx_observation_retire_src;
    else if (!(retire_check & (rx_credit_mask_src | rx_observation_valid_src))) retire_check <= 0;
  wire local_retired=(|retire_check) && !(|(retire_check & (rx_credit_mask_src | rx_observation_valid_src)));
  sle_io_retire retirement (
      .clk(l_clk),
      .resetn(source_resetn),
      .coordinator_request(coord_retire),
      .coordinator_ready(coord_retire_ready),
      .coordinator_done(coord_retire_done),
      .coordinator_code(coord_retire_code),
      .result_request(retire_issue ? retire_mask : 2'd0),
      .result_ready(retire_result_ready),
      .result_done(retire_result_done),
      .result_code(retire_result_code),
      .request(rx_observation_retire_src),
      .ready(rx_retire_ready_src),
      .done(local_retired),
      .code(2'd0),
      .idle()
  );
  wire coord_retire_error, capture_event_src;
  (* keep = "true" *) reg [31:0] reply_timing_src, reply_win_lo_src, reply_win_hi_src;
  (* keep = "true" *) reg [31:0] reply_comp_src, event_base_src;
  (* keep = "true" *) reg [15:0] reply_epoch_src, reply_pre_src;
  (* keep = "true" *) reg [6:0] reply_options_src;
  (* keep = "true" *) reg reply_primary_src, reply_lookahead_src;
  always @(posedge l_clk) begin
    // Switch apply is fenced from reservations. Capture again on reservation
    // to cover initial CONTEXT and in-place reconfiguration without a switch.
    if (switch_apply || capture_event_src) reply_timing_src <= reply_timing_cpu;
    if (capture_event_src) begin
      reply_win_lo_src <= win_open;
      reply_win_hi_src <= win_last;
      reply_comp_src <= target_time;
      reply_epoch_src <= event_epoch;
      event_base_src <= event_base;
      reply_pre_src <= pre;
      reply_options_src <= event_options;
      reply_primary_src <= primary_bank;
      reply_lookahead_src <= lookahead;
    end
  end
  sle_io_coordinator #(
      .FINAL_OBSERVATION(1),
      .ACK_RETIRE(1),
      .ASYNC_RESERVATION(1),
      .PHY_READY_FENCE(1),
      .RX_LMAC(RX_LMAC)
  ) coordinator (
      .cpu_clk(s_axi_aclk),
      .cpu_resetn(s_axi_aresetn),
      .start_cpu(coord_start),
      .close_cpu(coord_close),
      .event_valid_cpu(1'b1),
      .event_mask_cpu(action == 4 ? 2'b00 : action == 3 ? 2'b01 : 2'b11),
      .window_open_cpu(win_open),
      .window_last_cpu(win_last),
      .event_end_cpu({32'd0, event_end}),
      .event_end_src(rx_lmac_event_end_src),
      .event_seed_cpu(rx_seed),
      .event_seed_src(rx_lmac_event_seed_src),
      .idle_cpu(coord_idle),
      .ready_cpu(coord_ready),
      .failed_cpu(coord_failed),
      .finished_cpu(coord_finished),
      .l_clk(l_clk),
      .source_resetn(source_resetn),
      .capture_event_src(capture_event_src),
      .phy_ready_src(rx_phy_ready_src),
      .groups_drained_src(rx_groups_drained_src && rx_reply_groups_drained_src),
      .binding_fence_src(owner_fence || transfer_closed || instant_block_src),
      .lmac_enabled_src(owner_enable),
      .lmac_ready_src(rx_lmac_ready_src),
      .reserve_request(rx_reserve_request_src),
      .reserve_token(rx_reserve_token_src),
      .reserve_mask(rx_reserve_mask_src),
      .reserve_ready(rx_reserve_ready_src),
      .reserve_done(rx_reserve_done_src),
      .retire_ready(coord_retire_ready),
      .retire_done(coord_retire_done),
      .retire_code(coord_retire_code),
      .retire_error_src(coord_retire_error),
      .observation_request(observe_src),
      .observation_ready(rx_processing_drained_src),
      .observation_done(observe_done),
      .observation_error(1'b0),
      .final_observation_valid(rx_observation_valid_src),
      .credit_token(rx_credit_token_src),
      .credit_mask(rx_credit_mask_src),
      .reservation_ok(rx_reservation_ok_src),
      .observation_valid(rx_observation_valid_src),
      .observation_token(rx_observation_token_src),
      .observation_window_open(rx_observation_window_open_src),
      .observation_window_close(rx_observation_window_close_src),
      .observation_retire(coord_retire),
      .enable_src(reservation_enable_src),
      .format_trigger(format_src),
      .freeze_cpu(freeze),
      .stop_mb_flags_cpu(keep_window),
      .frozen_cpu(frozen),
      .drained_cpu(drained),
      .freeze_src(rx_freeze_src),
      .keep_window_src(rx_freeze_keep_window_src),
      .binding_idle_src(coord_binding_idle_src)
  );


  reg fire_cpu, permit_cpu, cancel_tx;
  reg  [19:0] launch_bundle;
  // Keep the independent absolute time domain alive through PHY reconfiguration.
  wire [31:0] failure_anchor;
  assign rx_failure_anchor_src = {32'd0, failure_anchor};
  wire load_ready;
  wire loaded;
  wire prepare_ready;
  wire prepared;
  wire reject;
  wire result_valid;
  wire taken;
  wire completed_long_reply;
  wire [7:0] result_code;
  wire unknown;
  wire tx_launch_idle;
  wire tx_transport_idle;
  wire [15:0] frame_take_id;
  wire [31:0] first_take32;
  wire [31:0] last_take32;
  wire exec_arm_load;
  wire exec_arm_cancel;
  wire exec_lmac_enable;
  wire [3:0] exec_arm_token;
  wire [7:0] exec_arm_tag;
  wire exec_tx_reply_busy;
  wire exec_tx_reply_take;
  wire exec_tx_other_take;
  wire exec_dac_profile_ok;
  wire exec_fire_toggle;
  wire exec_fire_flip;
  wire exec_fire_bank;
  wire [31:0] exec_fire_time32;
  wire [7:0] exec_fire_tag;
  wire exec_done_toggle;
  wire [3:0] exec_done_code;
  wire [7:0] exec_done_tag;
  wire exec_rx_groups_drained;
  assign rx_lmac_take_id_src = {48'd0, frame_take_id};
  // Upper byte identifies the FT2 profile; low byte is the symbol rate in MHz.
  // Decode at the write, outside the context/metadata and TX RAM write paths.
  reg four_pilots, is_ft2;
  reg [1:0] selected_ft2_rate;
  wire write_pilot4 = wd[31:8] == 2;
  wire write_rate_valid = wd[7:0] == 1 || wd[7:0] == 2 || wd[7:0] == 4;
  wire bound_ft2 = FT2_LINK && is_ft2;
  assign event_whitening = LONG_TX && bound_ft2;
  wire bound_ft1_a2_16 = MULTIRATE_LINK && binding_phy == 3;
  wire [1:0] bound_rate = bound_ft2 ? selected_ft2_rate :
                          MULTIRATE_LINK && binding_phy == 4 ? 2 :
                          MULTIRATE_LINK && binding_phy == 2 ? 1 :
                          bound_ft1_a2_16 || (MULTIRATE_LINK && binding_phy == 1 && rx_link_rate_cpu == 3) ? 3 : 0;
  // Access A1 has no connected TX candidate or SN/NESN state.
  wire access16 = bound_rate == 3 && !bound_ft1_a2_16;
  wire tx_lmac_mode = mode_bidir && !access16;
  wire [19:0] tx_info = tx_lmac_mode ?
      {raw_info[19:5], bank_nesn[load_bank], bank_sn[load_bank], raw_info[2:0]} : raw_info;
  // Hold each profile until l_clk acknowledges; idle reconfiguration uses
  // the same transfer as the initial BIND.
  reg [1:0] bound_rate_cpu, bound_rate_src;
  reg bound_rate_req_cpu, bound_rate_ack_src;
  (* ASYNC_REG = "TRUE" *) reg [1:0] bound_rate_ack_sync_cpu, bound_rate_req_sync_src;
  always @(posedge s_axi_aclk)
    if (!s_axi_aresetn) begin
      bound_rate_cpu <= 0;
      bound_rate_req_cpu <= 0;
      bound_rate_ack_sync_cpu <= 0;
    end else begin
      bound_rate_ack_sync_cpu <= {bound_rate_ack_sync_cpu[0], bound_rate_ack_src};
      if (bound_rate_req_cpu == bound_rate_ack_sync_cpu[1] && bound_rate != bound_rate_cpu) begin
        bound_rate_cpu <= bound_rate;
        bound_rate_req_cpu <= ~bound_rate_req_cpu;
      end
    end
  always @(posedge l_clk)
    if (!source_resetn) begin
      bound_rate_src <= 0;
      bound_rate_ack_src <= 0;
      bound_rate_req_sync_src <= 0;
    end else begin
      bound_rate_req_sync_src <= {bound_rate_req_sync_src[0], bound_rate_req_cpu};
      if (bound_rate_req_sync_src[1] != bound_rate_ack_src) begin
        bound_rate_src <= bound_rate_cpu;
        bound_rate_ack_src <= bound_rate_req_sync_src[1];
      end
    end
  (* ASYNC_REG = "TRUE" *) reg [1:0] ft2_format_sync;
  // Offset the FT1 header-derived end to the last Gaussian shaping sample.
  // The 8-SPS receiver reports its header one extra raw sample into the ramp.
  wire [31:0] reply_tail = RESIDENT && rx_lmac_security_src[720] &&
      !ft2_format_sync[1] && !reply_options_src[6] ?
      (bound_rate_src == 3 ? 32'd28 : bound_rate_src == 1 ? 32'd14 : 32'd7) : 32'd0;
  always @(posedge l_clk) ft2_format_sync <= {ft2_format_sync[0], bound_ft2};
  wire link_profile_matches = (binding_phy[31:8] == 0 || bound_ft2) && (bound_ft2 ? (rx_ft2_link_cpu && mode_bidir) : (!FT2_LINK || !rx_ft2_link_cpu)) &&
                              (!MULTIRATE_LINK || (bound_rate == rx_link_rate_cpu &&
                              bound_ft1_a2_16 == rx_ft1_a2_16_cpu &&
                              (bound_rate == 0 || (access16 ? (mode == 3 || mode_bidir) : mode_bidir))));
  wire dac_path_ok = epoch_valid_src;
  sle_phy_lmac_tx #(
      .LONG_TX(LONG_TX),
      .MULTIRATE(MULTIRATE_LINK),
      .FT2_ENABLE(FT2_LINK)
  ) transmitter (
      .ft2(bound_ft2),
      .ft2_factory(1'b0),
      .ft2_pilot4(four_pilots),
      .rate(bound_rate),
      .clk(s_axi_aclk),
      .resetn(s_axi_aresetn),
      .enabled(bound),
      .cancel(cancel_tx || stop_config_clear || !clear_done || rx_timed_change_cpu),
      .load(state == BANK_LOAD && load_ready),
      .load_bank(load_bank),
      .prepare(state == PREPARE && prepare_ready),
      .fire(fire_cpu),
      .reply(action == 2),
      .permit(permit_cpu),
      .retain_prepared(1'b1),
      .connect(connected),
      .lmac_mode(tx_lmac_mode),
      .frame_tag(bank_tag[load_bank]),
      .epoch_tag(event_epoch),
      .event_epoch_src(reply_epoch_src),
      .job_tag(event_tag),
      .event_base_src(event_base_src),
      .target32(target_time),
      .origin32(origin_relative),
      .event_end32(event_end),
      .rx_lo32(win_open),
      .rx_hi32(win_last),
      .length(length),
      .lid(active_lid),
      .seed(event_whitening ? tx_seed : bank_seed[load_bank]),
      .info(tx_info),
      .crc32(bank_flags[load_bank][1]),
      .peer_crc32(event_options[2]),
      .e_bit(event_options[0]),
      .peer_nesn(event_options[1]),
      .allow_self(event_options[3]),
      .mode_slot(event_options[6]),
      .crc_init(active_crc),
      .ifs(timing[31:16]),
      .slot(timing[15:0]),
      .pre(pre),
      .comp(target_time),
      .byte_valid(state == PAYLOAD_SEND),
      .byte_data(secure_offer && !loading_event ? cipher_byte : payload_data[byte_index[1:0]*8+:8]),
      .launch_valid(launch_bundle[19] && (primary_bank == launch_bundle[18] || lookahead)),
      .launch_bank(tx_lmac_mode ? launch_bundle[18] : primary_bank),
      .launch_empty(launch_bundle[17]),
      .launch_flip(launch_bundle[16]),
      .launch_frame(launch_bundle[15:0]),
      .load_ready(load_ready),
      .byte_ready(byte_ready),
      .loaded(loaded),
      .prepare_ready(prepare_ready),
      .prepared(prepared),
      .reject(reject),
      .quiet(tx_quiet),
      .result_valid(result_valid),
      .taken(taken),
      .completed_long_reply(completed_long_reply),
      .result_code(result_code),
      .unknown(unknown),
      .tx_launch_idle(tx_launch_idle),
      .tx_transport_idle(tx_transport_idle),
      .dac_clk(l_clk),
      .dac_tick(dac_tick),
      .profile_ok(dac_path_ok),
      .now_valid(!instant_block_src && rx_phy_ready_src && (!MULTIRATE_LINK || rx_link_rate_src == bound_rate_src) &&
                 (!FT2_LINK || rx_ft2_link_src == ft2_format_sync[1])),
      .absolute_valid(sample_valid_src),
      .epoch_valid(epoch_valid_src),
      .now32(now32_src),
      .absolute_now32(abs_now32_src),
      .source_base32(base32_src),
      .source_epoch_tag(epoch_src[15:0]),
      .tx_fence_src(instant_fence_src),
      .other_take(other_take),
      .reservation_enable(reservation_enable_src),
      .reply_token(rx_observation_token_src),
      .current_bank(current_bank),
      .prepared_nesn(rx_reply_prepared_queue),
      .rx_groups_drained(rx_reply_groups_drained_src),
      .dac_i(dac_i),
      .dac_q(dac_q),
      .dac_take(dac_take),
      .dac_last(dac_last),
      .dac_active(dac_active),
      .dac_index(dac_index),
      .frame_take_valid(rx_lmac_take_src),
      .frame_take_id(frame_take_id),
      .first_take32(first_take32),
      .last_take32(last_take32),
      .exec_arm_load(exec_arm_load),
      .exec_arm_cancel(exec_arm_cancel),
      .exec_arm_epoch(),
      .exec_arm_win_lo32(),
      .exec_arm_win_hi32(),
      .exec_arm_mode_slot(),
      .exec_arm_ifs(),
      .exec_arm_slot(),
      .exec_arm_pre(),
      .exec_arm_comp(),
      .exec_arm_crc32(),
      .exec_arm_e(),
      .exec_arm_peer_nesn(),
      .exec_arm_allow_self(),
      .exec_lmac_enable(exec_lmac_enable),
      .exec_arm_token(exec_arm_token),
      .exec_arm_tag(exec_arm_tag),
      .exec_tx_reply_busy(exec_tx_reply_busy),
      .exec_tx_reply_take(exec_tx_reply_take),
      .exec_tx_other_take(exec_tx_other_take),
      .exec_dac_profile_ok(exec_dac_profile_ok),
      .exec_fire_toggle(exec_fire_toggle),
      .exec_fire_flip(exec_fire_flip),
      .exec_fire_bank(exec_fire_bank),
      .exec_fire_time32(exec_fire_time32),
      .exec_fire_tag(exec_fire_tag),
      .exec_done_toggle(exec_done_toggle),
      .exec_done_code(exec_done_code),
      .exec_done_tag(exec_done_tag),
      .exec_rx_groups_drained(exec_rx_groups_drained)
  );
  sle_phy_reply_exec #(
      // The single DAC producer reports every accepted beat via tx_reply_take.
      .OTHER_TX_ENABLE(0),
      .EPOCH_WIDTH(16),
      .SELF_MASK_TAIL_PAIRS(SELF_MASK_TAIL_PAIRS),
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .TX_LMAC(TX_LMAC),
      .LMAC_IDENTITY(1),
      .MULTIRATE(MULTIRATE_LINK),
      .FT2_ENABLE(FT2_LINK)
  ) reply_executor (
      .ft2(rx_ft2_link_src),
      .ft2_pilot4(rx_ft2_pilot4_src),
      .ft2_last_center(rx_ft2_last32_src),
      .rate(rx_link_rate_src),
      .clk(l_clk),
      .rst(!source_resetn),
      .arm_load(exec_arm_load),
      .arm_cancel(exec_arm_cancel),
      .arm_epoch(reply_epoch_src),
      .epoch(epoch_src[15:0]),
      .epoch_valid(epoch_valid_src),
      .now_valid(rx_phy_ready_src && !instant_block_src),
      .abs_valid(sample_valid_src),
      .now32(now32_src),
      .abs_now32(abs_now32_src),
      .source_base32(base32_src),
      .arm_win_lo32(reply_win_lo_src),
      .arm_win_hi32(reply_win_hi_src),
      .arm_mode_slot(reply_options_src[6]),
      .arm_ifs(reply_timing_src[31:16]),
      .arm_slot(reply_timing_src[15:0]),
      .arm_pre(reply_pre_src),
      .arm_comp(reply_comp_src + reply_tail),
      .arm_crc32(reply_options_src[2]),
      .arm_e(reply_options_src[0]),
      .arm_peer_nesn(reply_options_src[1]),
      .arm_allow_self(reply_options_src[3]),
      .arm_tag(exec_arm_tag),
      .tx_reply_busy(exec_tx_reply_busy),
      .tx_reply_take(exec_tx_reply_take),
      .tx_other_take(exec_tx_other_take),
      .lmac_enable(exec_lmac_enable),
      .lmac_commit(rx_reply_commit_src && (reply_primary_src == rx_reply_bank_src || reply_lookahead_src)),
      .lmac_reply_nesn(rx_reply_nesn_src),
      .lmac_reply_bank(rx_reply_bank_src),
      .lmac_prepared_nesn(rx_reply_prepared_src),
      .lmac_context(rx_reply_context_src),
      .arm_token(exec_arm_token),
      .rx_retained_mode(reservation_enable_src),
      .rx_reservation_ok(rx_reservation_ok_src),
      .agg_hdr_valid(rx_agg_hdr_valid_src),
      .agg_hdr_lanes(rx_agg_hdr_lanes_src),
      .agg_hdr_agree_lanes(rx_agg_hdr_agree_lanes_src),
      .agg_hdr_within24_lanes(rx_agg_hdr_within24_lanes_src),
      .agg_hdr_sync32(rx_agg_hdr_sync32_src),
      .agg_hdr_info(rx_agg_hdr_info_src),
      .agg_body_valid(rx_agg_body_valid_src),
      .agg_body_ok_lanes(rx_agg_body_ok_lanes_src),
      .agg_body_fail_lanes(rx_agg_body_fail_lanes_src),
      .agg_body_trunc_lanes(rx_agg_body_trunc_lanes_src),
      .agg_body_sync_low(rx_agg_body_sync_low_src),
      .agg_terminal_low(rx_agg_terminal_low_src),
      .transport_publish_valid(rx_transport_publish_valid_src),
      .transport_publish_allow(rx_transport_publish_allow_src),
      .fire_toggle(exec_fire_toggle),
      .fire_flip(exec_fire_flip),
      .fire_bank(exec_fire_bank),
      .fire_time32(exec_fire_time32),
      .fire_tag(exec_fire_tag),
      .done_tag(exec_done_tag),
      .done_toggle(exec_done_toggle),
      .done_code(exec_done_code),
      .state(),
      .result(),
      .arm_error(),
      .last_anchor32(failure_anchor),
      .last_info(rx_failure_info_src),
      .last_body_delta(),
      .rx_failed(rx_failure_valid_src),
      .rx_failure_crc(rx_failure_crc_src),
      .rx_failure_terminal_low(rx_failure_terminal_low_src),
      .rx_groups_drained(exec_rx_groups_drained)
  );


  // Launch choice and timestamp are sampled together after reservation readiness.
  reg launch_request, launch_ack;
  (* ASYNC_REG="TRUE" *) reg [1:0]
      launch_sync, launch_return, elapsed_sync, format_sync, health_sync;
  reg [19:0] launch_source;
  reg [31:0] prepare_source;
  reg elapsed_source, format_toggle;
  reg format_captured;
  integer obs_index;
  (* keep = "true" *) reg [1:0] final_valid_cpu;
  (* keep = "true" *) reg final_take_cpu;
  (* keep = "true" *) reg [71:0] final_obs_cpu[0:1];
  (* keep = "true" *) reg [10:0] final_len_cpu[0:1];
  // EVENT admission requires all old RX slots retired. The captured
  // generation can serve slot commands directly once its receipts publish.
  (* keep = "true" *) reg [31:0] final_gen_cpu[0:1];
  (* keep = "true" *) reg [63:0] final_link_seq_cpu;
  (* keep = "true" *) reg [3:0] final_link_bits_cpu;
  (* keep = "true" *) reg
      final_link_cpu, final_ack_cpu, final_secure_cpu, final_plain_duplicate_cpu;
  (* keep = "true" *) reg [79:0] final_counters_cpu;
  (* keep = "true" *) reg [15:0] final_ack_tag_cpu, selected_reply_id_cpu;
  (* keep = "true" *) reg [31:0] final_first_take_cpu, final_last_take_cpu;
  reg [15:0] selected_reply_id;
  reg [ 1:0] final_valid;
  reg take_since_arm, final_take;
  reg [71:0] final_obs[0:1];
  reg [10:0] final_len[0:1];
  reg [31:0] final_gen[0:1];
  reg [63:0] final_link_seq;
  reg [3:0] final_link_bits;
  reg final_link, final_ack;
  reg final_secure, final_plain_duplicate;
  reg [79:0] final_counters;
  reg [15:0] final_ack_tag;
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      launch_sync <= 0;
      launch_ack <= 0;
      format_toggle <= 0;
    end else begin
      launch_sync <= {launch_sync[0], launch_request};
      if (launch_ack != launch_sync[1]) launch_ack <= launch_sync[1];
      if (format_src) format_toggle <= !format_toggle;
    end

  always @(posedge l_clk)
    if (!source_resetn) begin
      take_since_arm <= 0;
      elapsed_source <= 0;
    end else begin
      if (dac_take) take_since_arm <= 1;
      else if (launch_ack != launch_sync[1]) take_since_arm <= 0;
      elapsed_source <= mod_le32(rx_lmac_event_end_src[31:0], now32_src);
    end

  always @(posedge l_clk) begin
    if (launch_ack != launch_sync[1]) begin
      prepare_source <= abs_now32_src;
      launch_source <= {
        snapshot_valid,
        current_bank,
        snapshot_empty,
        rx_lmac_expected_nesn_src ^ rx_reply_prepared_queue[current_bank],
        snapshot_frame[15:0]
      };
    end
    if (launch_ack != launch_sync[1]) selected_reply_id <= 0;
    if (rx_reply_commit_src) selected_reply_id <= bank_tag[rx_reply_bank_src];
    if (format_src) begin
      final_take <= take_since_arm;
      final_valid <= rx_observation_valid_src;
      final_obs[0] <= {rx_observation0_src[127:88], rx_observation0_src[31:0]};
      final_obs[1] <= {rx_observation1_src[127:88], rx_observation1_src[31:0]};
      final_len[0] <= rx_observation_length0_src;
      final_len[1] <= rx_observation_length1_src;
      final_gen[0] <= rx_slot_generation0_src;
      final_gen[1] <= rx_slot_generation1_src;
      final_link_seq <= rx_lmac_state_src[95:32];
      final_link_bits <= rx_lmac_state_src[3:0];
      final_link <= rx_lmac_state_src[8];
      final_secure <= SECURITY_ENABLED && rx_lmac_security_src[720];
      final_plain_duplicate <= rx_lmac_state_src[10];
      final_counters <= SECURITY_ENABLED && rx_lmac_security_src[720] ?
          rx_lmac_state_src[175:96] : rx_lmac_counters_src;
      final_ack <= rx_lmac_ack_valid_src;
      final_ack_tag <= rx_lmac_acked_id_src[15:0];
    end
  end
  always @(posedge s_axi_aclk or negedge s_axi_aresetn)
    if (!s_axi_aresetn) begin
      snap_ack_sync <= 0;
      epoch_sync <= 0;
      quiet_sync <= 0;
      retire_return <= 0;
      launch_return <= 0;
      elapsed_sync <= 0;
      format_sync <= 0;
      health_sync <= 0;
    end else begin
      snap_ack_sync <= {snap_ack_sync[0], snap_ack};
      epoch_sync <= {epoch_sync[0], epoch_ready_src};
      quiet_sync <= {quiet_sync[0], source_quiet};
      retire_return <= {retire_return[0], retire_ack};
      launch_return <= {launch_return[0], launch_ack};
      elapsed_sync <= {elapsed_sync[0], elapsed_source};
      format_sync <= {format_sync[0], format_toggle};
      health_sync <= {health_sync[0], coord_retire_error};
    end

  // Replicate the local enable, never a synchronizer stage.
  (* max_fanout = 64 *) wire capture_format = format_sync[1] != format_captured;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) format_captured <= 0;
    else if (capture_format) begin
      format_captured <= format_sync[1];
      final_valid_cpu <= final_valid;
      final_take_cpu  <= final_take;
      for (obs_index = 0; obs_index < 2; obs_index = obs_index + 1) begin
        final_obs_cpu[obs_index] <= final_obs[obs_index];
        final_len_cpu[obs_index] <= final_len[obs_index];
        final_gen_cpu[obs_index] <= final_gen[obs_index];
      end
      {final_link_cpu, final_link_bits_cpu, final_link_seq_cpu} <= {
        final_link, final_link_bits, final_link_seq
      };
      {final_ack_cpu, final_ack_tag_cpu, final_secure_cpu, final_plain_duplicate_cpu} <= {
        final_ack, final_ack_tag, final_secure, final_plain_duplicate
      };
      final_counters_cpu <= final_counters;
      selected_reply_id_cpu <= selected_reply_id;
      {final_first_take_cpu, final_last_take_cpu} <= {first_take32, last_take32};
    end
  end

  localparam EV_IDLE=0,EV_RESERVE=1,EV_SNAPSHOT=2,EV_FIRE=3,EV_RUN=4,
    EV_LISTEN=5,EV_DRAIN=6,EV_FORMAT=7,EV_CHECK_PREPARE=8;
  reg [3:0] execution;
  reg start_event, cancel_event, format_seen, was_prepared, was_taken, was_fired, cancelled;
  reg [3:0] status;
  reg [5:0] reason;
  reg stop_available, clearing;
  assign start_stop = word_write && aw == 14'h0b0 && wd_nonzero && bound && !stop_busy &&
      !stop_available;
  reg [1:0] stop_mode;
  reg [5:0] stop_cause, stop_reason;
  reg [15:0] sw_faults;
  reg [31:0] stop_token, stop_ack, stop_summary, stop_sample, stop_identity;
  reg stop_active, stop_quarantine;
  reg fault_pending, fault_live;
  reg [5:0] fault_reason;
  reg fault_seen;
  wire external_fault=bound && (owner_fault_sync[1] || !epoch_sync[1] || clock_fault_cpu || health_sync[1]);
  wire result_fault=result_valid && !fire_cpu && execution==EV_RUN &&
    (result_code==8 || result_code==16 || result_code==38);
  wire hw_fault = external_fault || (bound && unknown) || result_fault;
  // A classified engine result keeps its ABI status/reason even if it also quarantines.
  wire abort_event = external_fault || quarantined || (unknown && !result_valid);
  wire first_preparation_late = instant_first_event && !mod_le32(
      prepared_at, instant_first_start[31:0] - 1'b1
  );
  wire host_stop_fault = word_write && aw == 14'h224 && stop_busy && wd >= 22 && wd <= 24;
  wire local_disposal_fault=(state==RETIRE_WAIT && retire_return[1]==retire_toggle && retire_failed) ||
    (state==SLOT_WAIT && rx_slot_ack_cpu==rx_slot_request_cpu && clearing && rx_slot_op_cpu<3 && rx_slot_code_cpu!=0);
  wire stop_argument_fault = start_stop && (stop_cause != 0 || sw_faults != 0);
  wire new_fault=local_disposal_fault || stop_argument_fault || (hw_fault && !fault_seen) || (word_write && aw==14'h0e0 && wd==1 && !quarantined) ||
    host_stop_fault;
  // Inhibit admission on the write edge. SEC takes the registered STOP
  // request and certifies erasure before a successful STOP is acknowledged.
  wire stop_cut = start_stop || freeze || stop_busy || stop_available ||
      (sec_revoke_valid && sec_revoke_all);
  assign stop_inhibit = stop_cut || quarantined;
  // Even after the cut, publish RESULTs (including faults) and retire the
  // corresponding source reservations. Only SQ admission is frozen.
  wire dma_sq_inhibit = stop_inhibit;
  reg stop_snapshot_req, stop_snapshot_ack;
  reg [31:0] stop_snapshot_src;
  (* ASYNC_REG="TRUE" *) reg [1:0] stop_req_sync, stop_ack_sync;
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      stop_req_sync <= 0;
      stop_snapshot_ack <= 0;
    end else begin
      stop_req_sync <= {stop_req_sync[0], stop_snapshot_req};
      if (stop_req_sync[1] != stop_snapshot_ack) stop_snapshot_ack <= stop_req_sync[1];
    end
  always @(posedge l_clk)
    if (stop_req_sync[1] != stop_snapshot_ack)
      stop_snapshot_src <= abs_now32_src;
  reg stop_sampling, stop_radio_timeout;
  reg [7:0] stop_observed;
  wire stop_dma_drained = stop_busy && dma_drained;
  // Check the live publication state alongside the registered DMA status:
  // the last result can appear on the very edge that closes the event.
  wire stop_results_retired;
  wire stop_drained = stop_dma_drained && stop_results_retired && drained && frozen &&
      tx_quiet && fastlock_quiet && !event_live && !schedule_pending && state == IDLE;
  wire clear_at_stop = (SEC_SUBSYSTEM || stop_mode == 2) &&
      !stop_quarantine && stop_reason == 0 && !quarantined;
  wire [7:0] stop_acks = {
    1'b0,
    state == IDLE && stop_dma_drained,
    !sw_faults[5] && !host_stop_fault && !stop_radio_timeout && fastlock_quiet,
    (!SECURITY_ENABLED || drained),
    (!mode_lmac || frozen),
    drained && frozen,
    !event_live,
    freeze
  };
  wire event_formatted = execution == EV_FORMAT && format_captured != format_seen && coord_idle;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      execution <= EV_IDLE;
      coord_start <= 0;
      coord_close <= 0;
      fire_cpu <= 0;
      permit_cpu <= 0;
      cancel_tx <= 0;
      launch_request <= 0;
      format_seen <= 0;
      was_fired <= 0;
      status <= 0;
      reason <= 0;
      was_prepared <= 0;
      was_taken <= 0;
      cancelled <= 0;
    end else begin
      coord_start <= 0;
      coord_close <= 0;
      fire_cpu <= 0;
      case (execution)
        EV_IDLE:
        if (start_event) begin
          coord_start <= 1;
          execution <= EV_RESERVE;
          cancel_tx <= 0;
          status <= 0;
          reason <= 0;
          was_prepared <= 0;
          was_taken <= 0;
          was_fired <= 0;
          cancelled <= 0;
        end
        EV_RESERVE:
        if (coord_ready || (action == 4 && coord_failed)) begin
          launch_request <= !launch_request;
          execution <= EV_SNAPSHOT;
        end else if (coord_failed) begin
          status <= 5;
          reason <= 18;
          execution <= EV_DRAIN;
        end
        EV_SNAPSHOT:
        if (launch_request == launch_return[1]) begin
          launch_bundle <= launch_source;
          prepared_at <= prepare_source;
          was_prepared <= 1;
          execution <= EV_CHECK_PREPARE;
        end
        EV_CHECK_PREPARE: begin
          if (first_preparation_late || (action != 3 && !mod_le32(
                  prepared_at, prepare_limit
              ))) begin
            status <= 5;
            reason <= 8;
            execution <= EV_DRAIN;
          end else execution <= action == 3 ? EV_LISTEN : EV_FIRE;
        end
        EV_FIRE: begin
          permit_cpu <= 1;
          fire_cpu   <= 1;
          was_fired  <= 1;
          execution  <= EV_RUN;
        end
        EV_RUN:
        if (result_valid && !fire_cpu) begin
          was_taken <= taken;
          permit_cpu <= 0;
          status <= result_code == 0 ? 0 : result_code == 8 ? 4 : 5;
          reason<=result_code==0 ? 0 : result_code==9 ? 8 :
            result_code==7 ? 22 : result_code==16 ? 24 :
            result_code==35 ? 25 : result_code==36 ? 10 :
            result_code==38 ? 24 : result_code==39 ? 8 : 6;
          // Long FT2 self frames exceed the RX history limit. Once the
          // complete reply has crossed the DAC and RX admission has ended,
          // drain the old groups without waiting out unused peer airtime.
          // Empty replies still need the normal calibration observation.
          execution <= result_code == 0 && action != 4 &&
              !(action == 2 && taken && completed_long_reply) ? EV_LISTEN : EV_DRAIN;
        end
        EV_LISTEN: if (elapsed_sync[1]) execution <= EV_DRAIN;
        EV_DRAIN:
        if (tx_quiet) begin
          coord_close <= 1;
          execution   <= EV_FORMAT;
          cancel_tx   <= 0;
          if (cancelled && was_fired) begin
            was_taken <= taken;
            status <= taken ? 3 : 2;
          end
        end
        EV_FORMAT:
        if (event_formatted) begin
          if (cancelled) begin
            was_taken <= was_fired && final_take_cpu;
            status <= was_fired && final_take_cpu ? 3 : 2;
            reason <= freeze ? 21 : was_fired && final_take_cpu ? 20 : 19;
          end
          format_seen <= format_captured;
          execution   <= EV_IDLE;
        end
      endcase
      if(execution!=EV_IDLE && execution!=EV_DRAIN && execution!=EV_FORMAT &&
        (cancel_event || freeze || abort_event || instant_block_cpu)) begin
        cancel_tx <= 1;
        permit_cpu <= 0;
        fire_cpu <= 0;
        execution <= EV_DRAIN;
        cancelled <= !abort_event;
        status <= abort_event ? 4 : 2;
        reason <= abort_event ? (clock_fault_cpu ? 22 : 24) : freeze ? 21 : 19;
      end
    end
  end


  // HP1 is the sole reader. Keep the head pinned until the CQ write
  // response and, for RX, the corresponding slot ACK are both known.
  reg [5:0] oldest, producer, cursor;
  reg [6:0] nonrx_count, rx_count;
  wire [6:0] ring_count = nonrx_count + rx_count;
  reg [15:0] next_seq;
  reg found_slot;
  reg [1:0] kind, found_kind;
  reg obs_slot, found_frame;
  reg [1:0] publish_rx;
  reg publish_event;
  reg [2:0] ring_word;
  reg [1:0] ctr_word;
  wire publish_complete = SECURITY_ENABLED ? (state == PUBLISH_CTR && ctr_word == 2) :
      (state == PUBLISH_WORD && ring_word == 7);

  reg [31:0] ring_data;
  reg [15:0] found_event;
  // Stage the selected fields once per RX receipt, off the ring write mux.
  reg [71:0] selected_obs;
  reg [10:0] selected_length;
  reg [15:0] selected_generation;
  always @(posedge s_axi_aclk)
    if (state == PUBLISH_FIND && kind == 1) begin
      selected_obs <= final_obs_cpu[obs_slot];
      selected_length <= final_len_cpu[obs_slot];
      selected_generation <= final_gen_cpu[obs_slot][15:0];
    end
  wire [127:0] obs = {selected_obs[71:32], 56'd0, selected_obs[31:0]};
  wire peer_link = !obs_slot && final_link_cpu;
  wire peer_header = peer_link && mode_bidir;
  wire peer_ack = peer_header && final_ack_cpu;
  wire [15:0] selected_tag=action==3 || !was_fired ? 0 :
    tx_lmac_mode && action==2 ? selected_reply_id_cpu :
    tx_lmac_mode ? launch_bundle[15:0] : bank_tag[primary_bank];
  // Only the peer observation can carry an authenticated payload. The first
  // duplicate after the plaintext-to-CCM handoff may still be a plain retry.
  wire protected_peer = SECURITY_ENABLED && final_secure_cpu && kind == 1 && !obs_slot;
  wire [2:0] mic_verdict = !protected_peer || final_plain_duplicate_cpu ? 3'd0 :
      obs[123:116] == 8'd13 ? 3'd3 :
      peer_link && (obs[127] || final_link_bits_cpu[3]) && obs[115:108] == 8'h22 ? 3'd2 : 3'd0;
  always @* begin
    ring_data = 0;
    case (ring_word)
      0:
      case (kind)
        0:
        ring_data = {
          was_taken, was_prepared, was_prepared, was_taken, kind, reason, status, event_tag
        };
        1:
        ring_data = {
          peer_ack,
          peer_header,
          peer_link,
          obs[127],
          kind,
          obs[121:116],
          1'b0,
          obs[126:124],
          event_tag
        };
        default: ring_data = {4'd0, kind, fault_reason, 4'd4, 16'd0};
      endcase
      1: ring_data = kind == 0 ? accepted : kind == 1 ? obs[31:0] : 0;
      2: ring_data = kind == 0 ? (was_prepared ? prepared_at : 0) : kind == 1 ? obs[31:0] : 0;
      3:
      ring_data=kind==0 ? (was_taken ? final_first_take_cpu : 0) : peer_link && kind==1 ? final_link_seq_cpu[31:0] : 0;
      4:
      ring_data=kind==0 ? (was_taken ? final_last_take_cpu : 0) : peer_link && kind==1 ? final_link_seq_cpu[63:32] : 0;
      5:
      ring_data=kind==0 ? {16'd0,selected_tag} : kind==1 ?
        {peer_ack ? final_ack_tag_cpu : 16'd0,selected_generation} : 0;
      6:
      ring_data=kind==0 ? (was_prepared ? prepare_slack : 0) : kind==1 ?
        {obs_slot,selected_length,obs[107:88]} : 0;
      7:
      ring_data = {
        1'b0,
        mic_verdict,
        kind == 1 && peer_link ? final_link_bits_cpu : 4'd0,
        kind == 1 ? obs[115:108] : 8'd0,
        next_seq
      };
    endcase
  end
  // Each entry has eight receipt words below address 512 and, in a secure
  // build, three counter words at the matching index in the upper half.
  (* ram_style="block" *)reg [31:0] result_ring  [0:1023];
  reg [31:0] ring_q;
  reg [31:0] counter_data;
  always @* begin
    counter_data = 0;
    if (protected_peer && peer_link) begin
      case (ctr_word)
        0: counter_data = final_counters_cpu[31:0];
        1: counter_data = final_counters_cpu[71:40];
        2: counter_data = {1'b1, 15'd0, final_counters_cpu[79:72], final_counters_cpu[39:32]};
        default: ;
      endcase
    end
  end
  wire counter_access = SECURITY_ENABLED &&
      (state == PUBLISH_CTR || state == CTR_READ || state == CTR_COPY);
  wire [9:0] ring_addr = {counter_access, cursor, counter_access ? {1'b0, ctr_word} : ring_word};
  always @(posedge s_axi_aclk) begin
    if (state == PUBLISH_WORD || (SECURITY_ENABLED && state == PUBLISH_CTR))
      result_ring[ring_addr] <= counter_access ? counter_data : ring_data;
    else ring_q <= result_ring[ring_addr];
  end

  reg  [ 8:0] copy_index;
  wire [ 9:0] next_copy_index = {1'b0, copy_index} + 10'd1;
  wire [10:0] copy_length = rx_slot_snapshot_cpu[320+:11];
  wire [ 9:0] copy_words = ({1'b0, copy_length} + 12'd3) >> 2;
  assign rx_slot_addr_cpu = copy_index;
  assign rx_slot_read_cpu = state == SLOT_READ;
  reg  [31:0] response_word;
  wire [ 3:0] health = {owner_fault_sync[1], unknown, quarantined, clock_fault_cpu};
  always @* begin
    response_word = 0;
    case (state)
      TIME_COPY:
      case (word_index)
        0: response_word = 32'h32544c53;
        1: response_word = snap_now_cpu[31:0];
        2: response_word = snap_now_cpu[63:32];
        3: response_word = snap_base_cpu[31:0];
        4: response_word = snap_base_cpu[63:32];
        5: response_word = snap_epoch_cpu[31:0];
        6: response_word = snap_epoch_cpu[63:32];
        7: response_word = {28'd0, snap_flags_cpu & (clock_fault_cpu ? 4'b1000 : 4'b1111)};
        8: response_word = {16'd0, snap_drops_cpu};
        default: response_word = {28'd0, health};
      endcase
      SLOT_HEADER:
      case (word_index)
        0: response_word = 32'h32584c53;
        1:
        response_word = {
          18'd0, rx_slot_index_cpu, rx_slot_snapshot_cpu[36], rx_slot_snapshot_cpu[37], copy_length
        };
        2: response_word = rx_slot_snapshot_cpu[192+:32];
        3: response_word = {rx_slot_snapshot_cpu[256+:12], rx_slot_snapshot_cpu[352+:20]};
      endcase
      RING_COPY: response_word = ring_q;
    endcase
  end
  // CQ headers are streamed directly. The DMA address counts from word
  // four, so rotate both addresses modulo 512 for a payload-only RAMB18.
  wire [8:0] payload_word_address = copy_index + 9'd4;
  always @(posedge s_axi_aclk)
    if (state == SLOT_COPY)
      response[payload_word_address] <= rx_slot_data_cpu;

  // A pre-bind snapshot has its own ten-word, read-only control bank.
  // The response BRAM and staging BRAM have no PS address or data inputs.
  (* ram_style="distributed" *) reg [31:0] time_words[0:9];
  always @(posedge s_axi_aclk)
    if (state == TIME_COPY && dma_active_op == 0)
      time_words[word_index] <= response_word;

  wire irq_any = fault_pending || (dma_enable ? dma_cq_irq_ready : ring_count != 0);
  reg [7:0] irq_mask;
  reg [7:3] irq_latched;
  wire [7:0] irq_raw = {
    irq_latched, (fault_pending || fault_live || dma_axi_error), stop_available, irq_any
  };
  wire [7:0] irq_pending = irq_raw & irq_mask;
  wire irq_clear_write = word_write && aw == SLIO_REG_IRQ_CLEAR;
  wire [7:3] irq_new_command = {
    TIMED_FASTLOCK && word_write && aw == 14'h348,
    TIMED_PHY && word_write && aw == 14'h2c8,
    sec_bvalid && sec_bresp == 0 && aw == 14'h408,
    time_request && !busy_port && !dma_port_owned,
    end_request && !busy_port && !dma_port_owned
  };
  wire [7:3] irq_complete = {
    fastlock_irq_event,
    instant_irq_event,
    sec_command_done,
    (state == TIME_COPY && word_index == 9 && dma_active_op == 0),
    (state == COMMAND_COMPLETE && dma_active_op == 0)
  };
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      irq_mask <= 0;
      irq_latched <= 0;
    end else begin
      if (word_write && aw == SLIO_REG_IRQ_MASK) irq_mask <= wd[7:0];
      irq_latched <= (irq_latched & ~(irq_new_command | ({5{irq_clear_write}} & wd[7:3]))) |
          irq_complete;
    end
  end
  always @(posedge s_axi_aclk)
    if (!s_axi_aresetn) irq <= 1'b0;
    else irq <= |(irq_raw & irq_mask);

  assign stop_results_retired = ring_count == 0 && needs_retire == 0 && !publish_event && !fault_pending;
  assign receipts_retired = rx_count == 0 && nonrx_count == {6'd0, fault_live};
  wire retained_secure_drained = coord_idle && crypto_tx_idle && tx_owner_ready &&
      !private_command_busy && (state == IDLE || state == CONTEXT_WAIT);
  wire plain_schedule_drained = frame_valid == 0 &&
      (!active_context_valid || (schedule_bound && active_slot_onehot[target]));
  wire can_fence = !event_live && needs_retire == 0 && receipts_retired && tx_quiet &&
      !owner_clear && !clearing && state != CLEAR_WAIT &&
      (resident_mode ? retained_secure_drained : plain_schedule_drained);
  // A refused SQ entry can temporarily occupy the decoder. Once the outgoing
  // epoch is closed, keep the fence asserted through apply or cancellation.
  reg retained_fence;
  always @(posedge s_axi_aclk)
    if (!s_axi_aresetn || !schedule_pending) retained_fence <= 0;
    else if (resident_mode && can_fence) retained_fence <= 1;
  assign schedule_drained = can_fence || (schedule_pending && retained_fence);
  wire bundle_retired = !event_live && needs_retire == 0 && coord_idle && receipts_retired;
  // Decode MMIO banks locally on AR, merge only the selected read data.
  wire read_aligned = s_axi_araddr[1:0] == 0;
  wire read_mmio = s_axi_araddr[13:10] == 0;
  wire read_build_id = s_axi_araddr[9:5] == 1;
  wire read_instant = TIMED_PHY && s_axi_araddr >= 14'h2c0 && s_axi_araddr <= 14'h308;
  wire read_fastlock = TIMED_FASTLOCK && s_axi_araddr[13:6] == 8'h0d;
  wire [8:0] read_select = DMA_MASTER && dma_mmio_read ? 9'h100 :
      !read_mmio ? 9'd0 : read_build_id ? 9'h01 :
      !read_aligned ? 9'd0 : read_instant ? 9'h40 : read_fastlock ? 9'h80 :
      (9'b1 << s_axi_araddr[9:7]) & 9'h3f;
  reg [8:0] read_bank;
  reg [31:0] read_data_bank[0:8], read_hold[0:8];
  reg [31:0] read_data_merged;
  always @(posedge s_axi_aclk) if (read_start) read_bank <= read_select;

  // HP1 is another one-hot bank. Avoid a final 32-bit priority mux.
  always @* begin
    read_data_bank[6] = instant_read_data;
    read_data_bank[7] = fastlock_read_data;
    read_data_bank[8] = dma_mmio_rdata;
  end
  for (genvar rd = 0; rd < 9; rd = rd + 1) begin : capture_read_bank
    always @(posedge s_axi_aclk)
      if (read_start && read_select[rd])
        read_hold[rd] <= read_data_bank[rd];
  end
  integer read_index;
  always @* begin
    read_data_merged = 0;
    for (read_index = 0; read_index < 9; read_index = read_index + 1)
    read_data_merged = read_data_merged | ({32{read_bank[read_index]}} & read_hold[read_index]);
  end

  always @* begin
    if (read_build_id) read_data_bank[0] = BUILD_ID[s_axi_araddr[4:2]*32+:32];
    else
      case (s_axi_araddr[6:2])
        5'h00: read_data_bank[0] = 32'h31494c53;
        5'h01: read_data_bank[0] = RX_RESERVATIONS ? 32'h00010001 : 32'h00010000;
        5'h02: read_data_bank[0] = 16384;
        5'h03:
        read_data_bank[0] = {
          27'd0, (stop_busy || stop_available), irq_any, quarantined, busy_port, bound
        };
        5'h10:
        read_data_bank[0] = 32'h1 | (DMA_MASTER ? SLIO_CAP_DMA_OBJECTS : 0) | (SECURITY_ENABLED ? 32'h80 : 0) | (TX_LMAC ? 32'h20000 : 0) |
          (SEC_SUBSYSTEM ? SLIO_CAP_SEC_SUBSYSTEM : 0) | SLIO_CAP_IRQ |
          (TIMED_PHY ? 32'h00080000 : 0) | (TIMED_FASTLOCK ? 32'h00000100 : 0) |
          (LONG_TX && TIMED_FASTLOCK && SECURITY_ENABLED && TX_LMAC && FT2_LINK ? 32'h00200000 : 0) |
          (LONG_TX && SECURITY_ENABLED && TX_LMAC && FT2_LINK ? 32'h00010000 : 0);
        SLIO_REG_IRQ_MASK[6:2]: read_data_bank[0] = {24'd0, irq_mask};
        SLIO_REG_IRQ_PENDING[6:2]: read_data_bank[0] = {24'd0, irq_pending};
        5'h1b: read_data_bank[0] = command_ack;
        5'h1c: read_data_bank[0] = code;
        SLIO_REG_IRQ[6:2], SLIO_REG_IRQ_CLEAR[6:2]: read_data_bank[0] = {24'd0, irq_raw};
        default: read_data_bank[0] = 0;
      endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h00:   read_data_bank[1] = time_token;
      5'h01:   read_data_bank[1] = time_ack;
      5'h06:   read_data_bank[1] = 1;
      5'h07:   read_data_bank[1] = bound ? instant_active_phy : 0;
      5'h08:   read_data_bank[1] = nonrx_count;
      5'h09:   read_data_bank[1] = rx_count;
      5'h0b:   read_data_bank[1] = health;
      5'h0d:   read_data_bank[1] = stop_ack;
      5'h16:   read_data_bank[1] = bound;
      5'h18:   read_data_bank[1] = quarantined;
      5'h19:   read_data_bank[1] = clear_done;
      5'h1a:   read_data_bank[1] = 2;
      5'h1b:   read_data_bank[1] = 2208;
      default: read_data_bank[1] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h0a: read_data_bank[2] = mode;
      5'h0b:
      read_data_bank[2] = {
        28'd0, event_live || needs_retire != 0, event_released, event_terminal, event_live
      };
      default: read_data_bank[2] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      0, 1, 2, 3, 4, 5, 6, 7, 8, 9: read_data_bank[3] = time_words[s_axi_araddr[5:2]];
      5'h0e: read_data_bank[3] = 'h800;
      5'h0f: read_data_bank[3] = bundle_retired;
      default: read_data_bank[3] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h05:   read_data_bank[4] = stop_ack;
      5'h06:   read_data_bank[4] = stop_summary;
      5'h07:   read_data_bank[4] = stop_sample;
      5'h08:   read_data_bank[4] = stop_identity;
      default: read_data_bank[4] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h09:
      read_data_bank[5] = {
        PS_RETAINED_SCHEDULE != 0,
        RESIDENT != 0,
        15'd0,
        target,
        3'd0,
        schedule_bound,
        1'b0,
        active_slot,
        2'd0,
        schedule_rejected,
        schedule_pending
      };
      5'h0b: read_data_bank[5] = SELF_MASK_TAIL_PAIRS;
      default: read_data_bank[5] = 0;
    endcase
  end
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      aw_valid <= 0;
      w_valid <= 0;
      wd <= 0;
      wd_nonzero <= 0;
      s_axi_bvalid <= 0;
      s_axi_bresp <= 0;
      reading <= 0;
      sec_reading <= 0;
      s_axi_rvalid <= 0;
      s_axi_rresp <= 0;
      s_axi_rdata <= 0;
    end else begin
      if (s_axi_awready && s_axi_awvalid) begin
        aw <= s_axi_awaddr;
        aw_valid <= 1;
      end
      if (s_axi_wready && s_axi_wvalid) begin
        wd <= s_axi_wdata;
        wd_nonzero <= |s_axi_wdata;
        strobes <= s_axi_wstrb;
        w_valid <= 1;
      end
      if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 0;
      if (sec_bvalid) begin
        aw_valid <= 0;
        w_valid <= 0;
        wd <= 0;
        wd_nonzero <= 0;
        s_axi_bvalid <= 1;
        s_axi_bresp <= sec_bresp;
      end else if (write) begin
        aw_valid <= 0;
        w_valid  <= 0;
        if (SECURITY_ENABLED && private_write) begin
          wd <= 0;
          wd_nonzero <= 0;
        end
        s_axi_bvalid <= 1;
        s_axi_bresp <= retired_write || (DMA_MASTER && dma_mmio_write && dma_mmio_error) ||
            private_write || aw[1:0] != 0 || !(&strobes) ||
            ((busy_port || dma_port_owned) && (end_request || time_request)) ? 2'b10 : 2'b00;
      end
      if (s_axi_rvalid && s_axi_rready) s_axi_rvalid <= 0;
      if (read_start && sec_read_address) sec_reading <= 1;
      else if (read_start) begin
        reading <= 1;
        s_axi_rresp <= s_axi_araddr[1:0] != 0 ? 2'b10 : 0;
      end
      if (sec_reading && sec_rvalid) begin
        sec_reading  <= 0;
        s_axi_rvalid <= 1;
        s_axi_rdata  <= sec_rdata;
        s_axi_rresp  <= sec_rresp;
      end else if (reading) begin
        reading <= 0;
        s_axi_rvalid <= 1;
        s_axi_rdata <= read_data_merged;
      end
    end
  end


  assign dma_transport_ready = state == IDLE;
  generate
    if (DMA_MASTER) begin : ring_dma
      sle_io_axi_dma #(
          .COUNTERS(SECURITY_ENABLED)
      ) dma (
          .clk(s_axi_aclk),
          .resetn(s_axi_aresetn),
          .sq_inhibit(dma_sq_inhibit),
          .mmio_write(dma_mmio_write),
          .mmio_waddr(aw[5:0]),
          .mmio_wdata(wd),
          .mmio_raddr(s_axi_araddr[5:0]),
          .mmio_rdata(dma_mmio_rdata),
          .mmio_error(dma_mmio_error),
          .enable(dma_enable),
          .quiet(dma_quiet),
          .drained(dma_drained),
          .axi_error(dma_axi_error),
          .cq_irq_ready(dma_cq_irq_ready),
          .result_pending(ring_count != 0),
          .result_busy(!stop_results_retired || event_formatted),
          .stage_write(dma_stage_write),
          .stage_addr(dma_stage_addr),
          .stage_data(dma_stage_data),
          .transport_op(dma_transport_op),
          .transport_request(dma_transport_request),
          .transport_ready(dma_transport_ready),
          .sequence_id(dma_sequence_id),
          .request_bytes(dma_request_bytes),
          .slot_index(dma_slot_index),
          .slot_generation(dma_slot_generation),
          .slot_already_released(slot_released[dma_slot_index]),
          .transport_done(dma_transport_done),
          .transport_code(command_result),
          .transport_reject(reject_reason),
          .result_word_valid(state == RING_COPY || state == CTR_COPY || state == TIME_COPY ||
            state == SLOT_HEADER),
          .result_word_index(state == CTR_COPY ? 4'd8 + {2'd0,ctr_word} :
            state == RING_COPY ? {1'b0,ring_word} : word_index),
          .result_word(state == CTR_COPY ? (bound ? ring_q : 32'd0) : response_word),
          .response_read(dma_response_read),
          .response_addr(dma_response_addr),
          .response_data(response_q),
          .m_axi_dma_awid(m_axi_dma_awid),
          .m_axi_dma_awaddr(m_axi_dma_awaddr),
          .m_axi_dma_awlen(m_axi_dma_awlen),
          .m_axi_dma_awsize(m_axi_dma_awsize),
          .m_axi_dma_awburst(m_axi_dma_awburst),
          .m_axi_dma_awlock(m_axi_dma_awlock),
          .m_axi_dma_awcache(m_axi_dma_awcache),
          .m_axi_dma_awprot(m_axi_dma_awprot),
          .m_axi_dma_awqos(m_axi_dma_awqos),
          .m_axi_dma_awvalid(m_axi_dma_awvalid),
          .m_axi_dma_awready(m_axi_dma_awready),
          .m_axi_dma_wid(m_axi_dma_wid),
          .m_axi_dma_wdata(m_axi_dma_wdata),
          .m_axi_dma_wstrb(m_axi_dma_wstrb),
          .m_axi_dma_wlast(m_axi_dma_wlast),
          .m_axi_dma_wvalid(m_axi_dma_wvalid),
          .m_axi_dma_wready(m_axi_dma_wready),
          .m_axi_dma_bid(m_axi_dma_bid),
          .m_axi_dma_bresp(m_axi_dma_bresp),
          .m_axi_dma_bvalid(m_axi_dma_bvalid),
          .m_axi_dma_bready(m_axi_dma_bready),
          .m_axi_dma_arid(m_axi_dma_arid),
          .m_axi_dma_araddr(m_axi_dma_araddr),
          .m_axi_dma_arlen(m_axi_dma_arlen),
          .m_axi_dma_arsize(m_axi_dma_arsize),
          .m_axi_dma_arburst(m_axi_dma_arburst),
          .m_axi_dma_arlock(m_axi_dma_arlock),
          .m_axi_dma_arcache(m_axi_dma_arcache),
          .m_axi_dma_arprot(m_axi_dma_arprot),
          .m_axi_dma_arqos(m_axi_dma_arqos),
          .m_axi_dma_arvalid(m_axi_dma_arvalid),
          .m_axi_dma_arready(m_axi_dma_arready),
          .m_axi_dma_rid(m_axi_dma_rid),
          .m_axi_dma_rdata(m_axi_dma_rdata),
          .m_axi_dma_rresp(m_axi_dma_rresp),
          .m_axi_dma_rlast(m_axi_dma_rlast),
          .m_axi_dma_rvalid(m_axi_dma_rvalid),
          .m_axi_dma_rready(m_axi_dma_rready)
      );
    end else begin : no_ring_dma
      assign dma_enable = 0;
      assign dma_quiet = 1;
      assign dma_drained = 1;
      assign {dma_axi_error, dma_cq_irq_ready, dma_mmio_error, dma_mmio_rdata,
        dma_stage_write, dma_stage_addr, dma_stage_data, dma_transport_op,
        dma_transport_request, dma_sequence_id, dma_request_bytes,
        dma_slot_index, dma_slot_generation, dma_response_read, dma_response_addr} = 0;
      assign m_axi_dma_awid = 0;
      assign m_axi_dma_awaddr = 0;
      assign m_axi_dma_awlen = 0;
      assign m_axi_dma_awsize = 0;
      assign m_axi_dma_awburst = 0;
      assign m_axi_dma_awlock = 0;
      assign m_axi_dma_awcache = 0;
      assign m_axi_dma_awprot = 0;
      assign m_axi_dma_awqos = 0;
      assign m_axi_dma_awvalid = 0;
      assign m_axi_dma_wid = 0;
      assign m_axi_dma_wdata = 0;
      assign m_axi_dma_wstrb = 0;
      assign m_axi_dma_wlast = 0;
      assign m_axi_dma_wvalid = 0;
      assign m_axi_dma_bready = 0;
      assign m_axi_dma_arid = 0;
      assign m_axi_dma_araddr = 0;
      assign m_axi_dma_arlen = 0;
      assign m_axi_dma_arsize = 0;
      assign m_axi_dma_arburst = 0;
      assign m_axi_dma_arlock = 0;
      assign m_axi_dma_arcache = 0;
      assign m_axi_dma_arprot = 0;
      assign m_axi_dma_arqos = 0;
      assign m_axi_dma_arvalid = 0;
      assign m_axi_dma_rready = 0;
    end
  endgenerate

  localparam CLEAR_SLOTS = 38, CLEAR_OWNER = 39;
  reg explicit_time, context_release, context_fail_release, end_session;
  assign session_destroy = SEC_SUBSYSTEM ? sec_global_issue :
      state == CLEAR_OWNER || (clear_at_stop && stop_drained && !stop_config_clear);
  assign erase_complete = erase_return[1] == erase_request && !mirror_wiping && !private_busy;
  reg [15:0] last_cmd;
  // Validate the wire encoding before the owner can seal an immutable offer.
  wire [10:0] staged_length = identity[26:16];
  wire staged_secure = SECURITY_ENABLED && !access16 && active_protected_context && staged_length != 0;
  wire [11:0] mic_length = {1'b0, staged_length} + 12'd4;
  wire long_profile = LONG_TX && bound_ft2 && bound_rate == 2 && !four_pilots &&
                      tx_lmac_mode && active_protected_context;
  wire long_data = long_profile && staged_secure && flags[1] &&
                   descriptor[3][1:0] == 0 && !flags[2];
  wire long_resident = LONG_TX && ((frame_valid[0] && bank_wire_len[0] > 255) ||
                                  (frame_valid[1] && bank_wire_len[1] > 255));
  wire frame_encoding_ok=descriptor[3][31:20]==0 && (flags[1] ?
    (descriptor[3][19:9]==staged_length && descriptor[3][2]==(staged_length==0)) :
    (staged_length<=255 && descriptor[3][19:12]==staged_length && !flags[2] &&
     active_lid==24'hffffff && active_crc==32'h00555555));
  wire releasing_last = (context_valid & ~(8'b1 << flags[10:8])) == 0;
  wire tx_bank_match = frame_valid[1] && bank_tag[1] == descriptor[3][15:0];
  wire tx_found = tx_bank_match || (frame_valid[0] && bank_tag[0] == descriptor[3][15:0]);
  wire look_found = frame_valid[!tx_bank_match] && bank_tag[!tx_bank_match] == descriptor[3][31:16];
  wire [2:0] request_action = flags[5:3];
  wire [9:0] frame_words = ({1'b0, identity[26:16]} + 12'd3) >> 2;
  wire [1:0] host_mask = rx_slot_index_cpu ? 2'b10 : 2'b01;
  wire [1:0] clear_remaining = needs_retire & slot_frame;
  // A simultaneous BIND has priority. From the accepted RX request through
  // STOP acknowledgement the peer's CPU-domain lock excludes every BIND.
  assign rx_fast_permit_cpu = MULTIRATE_RX && !bound && !rx_fast_exclusive_cpu && clear_done && !quarantined &&
      !busy_port && !stop_busy && !stop_available && tx_quiet && quiet_sync[1] &&
      !(word_write && aw == 'h0d8 && wd == 1);
  assign rx_reconfig_permit_cpu = MULTIRATE_RX && bound && !rx_fast_exclusive_cpu && clear_done &&
      !quarantined && !busy_port && !event_live && !schedule_pending && !stop_busy &&
      !stop_available && !instant_lock_slots && !instant_block_cpu && fastlock_quiet &&
      tx_quiet && quiet_sync[1];
  // Global revoke and registered STOP already assert stop_inhibit. Keep
  // their drain/erase logic off the PHY cancel and transmitter paths.
  wire instant_stop = stop_inhibit || (!SEC_SUBSYSTEM && state == CLEAR_OWNER);
  wire instant_clear = !bound || stop_config_clear;
  wire instant_old_event = instant_pending && !mod_le32(descriptor[8], instant_cutoff - 1'b1);
  wire instant_submit_in_range = mod_le32(
      instant_first_apply + 1'b1, descriptor[7]
  ) && mod_le32(
      descriptor[7], instant_first_start[31:0] - 1'b1
  );
  wire instant_rx_in_range = request_action == 4 || mod_le32(instant_first_apply, descriptor[4]);
  wire instant_tx_in_range = request_action == 2 || request_action == 3 || mod_le32(
      instant_first_apply, descriptor[6]
  );
  wire instant_new_event = !instant_first_event ||
      (instant_submit_in_range && instant_rx_in_range && instant_tx_in_range);
  if (TIMED_FASTLOCK) begin : timed_fastlock
    sle_io_fastlock reservation (
        .cpu_clk(s_axi_aclk),
        .cpu_resetn(s_axi_aresetn),
        .source_clk(l_clk),
        .source_resetn(source_resetn),
        .write(word_write && aw[13:6] == 8'h0d),
        .write_word(aw[5:2]),
        .read_word(s_axi_araddr[5:2]),
        .write_data(wd),
        .read_data(fastlock_read_data),
        .arm_allowed_cpu(bound && !schedule_pending && !rx_fast_exclusive_cpu &&
            !instant_pending && !instant_first_event && !clock_fault_cpu),
        .stop_cpu(instant_stop || !bound || clock_fault_cpu),
        .quiet_cpu(fastlock_quiet),
        .pending_cpu(),
        .ready_cpu(fastlock_ready),
        .irq_event_cpu(fastlock_irq_event),
        .owned_cpu(fastlock_owned),
        .now_src(now_src),
        .time_valid_src(epoch_valid_src && sample_valid_src),
        .idle_src(coord_binding_idle_src && rx_groups_drained_src && rx_reply_groups_drained_src),
        .select_owned_src(fastlock_select_owned),
        .select_slot_src(fastlock_select_slot)
    );
  end else begin : no_timed_fastlock
    assign fastlock_quiet = 1;
    assign {fastlock_ready, fastlock_owned, fastlock_read_data, fastlock_irq_event,
        fastlock_select_owned, fastlock_select_slot} = 0;
  end
  if (TIMED_PHY) begin : timed_phy
    wire [4:0] mmio_write_word = aw[6:2] - 5'd16;
    wire [4:0] mmio_read_word = s_axi_araddr[6:2] - 5'd16;
    wire other_owner = |((context_valid | owner_slots) & ~active_slot_onehot);
    wire source_profile_matches = rx_link_rate_src == bound_rate_src &&
        rx_ft2_link_src == ft2_format_sync[1];
    sle_io_phy_instant reservation (
        .cpu_clk(s_axi_aclk),
        .cpu_resetn(s_axi_aresetn),
        .source_clk(l_clk),
        .source_resetn(source_resetn),
        .write(word_write && aw >= 14'h2c8 && aw <= 14'h2e8),
        .write_word(mmio_write_word),
        .read_word(mmio_read_word),
        .write_data(wd),
        .read_data(instant_read_data),
        .arm_allowed_cpu(bound && resident_mode && mode_bidir && active_protected_context &&
            !other_owner && !schedule_pending && !busy_port && !sec_privacy_fence && fastlock_quiet &&
            link_profile_matches && rx_timed_legal_cpu && active_crc_mode == 0 && timing[15:0] != 0),
        .stop_cpu(instant_stop),
        .clear_scope_cpu(instant_clear),
        .active_slot_cpu(active_slot),
        .bound_phy_cpu(bound ? binding_phy : 32'd0),
        .tx_ready_cpu(load_ready && tx_transport_idle),
        .ingress_idle_cpu(!busy_port && !event_live && coord_idle && tx_quiet && crypto_tx_idle && tx_owner_ready),
        .first_prepared_cpu(execution == EV_CHECK_PREPARE && !first_preparation_late &&
            (action == 3 || mod_le32(
            prepared_at, prepare_limit
        ))),
        .pending_cpu(instant_pending),
        .irq_event_cpu(instant_irq_event),
        .lock_slots_cpu(instant_lock_slots),
        .ingress_fenced_cpu(instant_ingress_fenced),
        .block_cpu(instant_block_cpu),
        .failed_slots_cpu(instant_failed_slots),
        .cutoff_cpu(instant_cutoff),
        .active_phy_cpu(instant_active_phy),
        .first_event_cpu(instant_first_event),
        .first_start_cpu(instant_first_start),
        .first_apply_cpu(instant_first_apply),
        .change_cpu(rx_timed_change_cpu),
        .target_cpu(rx_timed_target_cpu),
        .now_src(now_src),
        .clock_valid_src(epoch_valid_src && sample_valid_src),
        .old_rx_legal_src(rx_timed_legal_src && source_profile_matches &&
            rx_ft2_link_src != rx_timed_target_src[0] && rx_lmac_security_src[720] && rx_lmac_ready_src),
        .rx_ready_src(rx_timed_ready_src),
        .tx_ready_src(dac_path_ok && source_profile_matches),
        .drained_src(coord_binding_idle_src && rx_groups_drained_src && rx_secure_drained_src &&
            rx_context_drained_source && rx_reply_groups_drained_src),
        .active_slot_src(rx_active_slot_queue),
        .next_slot_src(rx_switch_accept_queue ? rx_switch_slot_queue : rx_active_slot_queue),
        .external_fence_src(tx_fence_src),
        .fence_src(instant_fence_src),
        .block_src(instant_block_src),
        .change_src(rx_timed_change_src),
        .target_src(rx_timed_target_src)
    );
  end else begin : no_timed_phy
    assign instant_fence_src = tx_fence_src;
    assign {instant_pending, instant_lock_slots, instant_ingress_fenced, instant_block_cpu, instant_failed_slots,
        instant_first_event, instant_block_src, instant_cutoff,
        instant_first_start, instant_first_apply, instant_read_data, instant_irq_event,
        rx_timed_change_src, rx_timed_target_src, rx_timed_change_cpu, rx_timed_target_cpu} = 0;
    assign instant_active_phy = binding_phy;
  end
  wire legal_mode = wd == 0 || wd == 3 || (RX_LMAC && wd == 4) || (TX_LMAC && RX_LMAC && wd == 5);
  wire modifying_cmd = descriptor[0] == SECURITY_MAGIC || descriptor[0] == CONTEXT_MAGIC || descriptor[0] == FRAME_MAGIC ||
    descriptor[0] == EVENT_MAGIC || (control && opcode >= 1 && opcode <= 3);
  wire complete_modifying = state == COMMAND_COMPLETE && command_result == 0 && modifying_cmd;
  task finish(input [3:0] result_status);
    begin
      // The AXI port remains busy while the registered outcome is published.
      command_result <= result_status;
      state <= COMMAND_COMPLETE;
    end
  endtask
  task pop_result;
    begin
      oldest <= oldest + 1'b1;
      if (found_kind == 1) rx_count <= rx_count - 1'b1;
      else begin
        nonrx_count <= nonrx_count - 1'b1;
        if (found_kind == 2) fault_live <= 0;
        else if (found_event == event_tag) event_released <= 1;
      end
    end
  endtask
  task launch_event;
    begin
      event_tag <= flags[31:16];
      event_live <= 1;
      event_terminal <= 0;
      event_released <= 0;
      start_event <= 1;
      finish(0);
    end
  endtask
  task begin_clear;
    begin
      clearing <= 1;
      clear_done <= 0;
      context_release <= 0;
      state <= CLEAR_SLOTS;
    end
  endtask
  integer bank;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      state <= IDLE;
      dma_active_op <= 0;
      mode <= 0;
      bound <= 0;
      binding_phy <= 0;
      four_pilots <= 0;
      is_ft2 <= 0;
      selected_ft2_rate <= 0;
      protected_context <= 0;

      security_revoke <= 0;
      security_revoke_wait <= 0;
      owner_only_erase <= 0;
      erase_request <= 0;
      erase_target <= 0;
      context_fail_release <= 0;
      physical_valid <= 0;
      extended_frame <= 0;
      bank_secure <= 0;
      bank_wire_len[0] <= 0;
      bank_wire_len[1] <= 0;
      clear_done <= 1;
      clearing <= 0;
      end_session <= 0;
      command_token <= 0;
      request_bytes <= 0;
      command_ack <= 0;
      command_result <= 0;
      code <= 0;
      {invalid_event, missed_submit} <= 0;
      snap_request <= 0;
      time_token <= 0;
      time_ack <= 0;
      context_valid <= 0;
      owner_slots <= 0;
      reset_schedule <= 0;
      active_slot <= 0;
      active_slot_onehot <= 8'b1;
      reply_timing_cpu <= 0;
      {active_conn16, active_lid, active_crc, timing, initial_bits,
       active_crc_mode, active_max_tx_wire} <= 0;
      target <= 0;
      restore_keys <= 0;
      schedule_bound <= 0;
      schedule_pending <= 0;
      schedule_rejected <= 0;
      frame_valid <= 0;
      bank_security_start <= 0;
      sealed_banks <= 0;
      owner_clear <= 0;
      start_event <= 0;
      cancel_event <= 0;
      event_live <= 0;
      event_terminal <= 0;
      event_released <= 0;
      event_tag <= 0;
      last_cmd <= 0;
      needs_retire <= 0;
      slot_frame <= 0;
      slot_acked <= 0;
      slot_released <= 0;
      retire_toggle <= 0;
      rx_slot_request_cpu <= 0;
      rx_slot_op_cpu <= 0;
      rx_slot_index_cpu <= 0;
      rx_slot_generation_cpu <= 0;
      nonrx_count <= 0;
      rx_count <= 0;
      next_seq <= 1;
      publish_event <= 0;
      publish_rx <= 0;
      oldest <= 0;
      producer <= 0;
      fault_pending <= 0;
      fault_live <= 0;
      fault_seen <= 0;
      quarantined <= 0;
      freeze <= 0;
      keep_window <= 0;
      stop_token <= 0;
      stop_ack <= 0;
      stop_available <= 0;
      stop_busy <= 0;
      stop_sampling <= 0;
      stop_config_clear <= 0;
      stop_radio_timeout <= 0;
      stop_snapshot_req <= 0;
      stop_ack_sync <= 0;
      stop_mode <= 1;
      stop_cause <= 0;
      sw_faults <= 0;
      stop_reason <= 0;
      stop_summary <= 0;
      stop_sample <= 0;
      stop_identity <= 0;
    end else begin
      start_event <= 0;
      cancel_event <= 0;
      owner_clear <= 0;
      reset_schedule <= 0;
      stop_ack_sync <= {stop_ack_sync[0], stop_snapshot_ack};
      security_revoke <= 0;
      fault_seen <= hw_fault;
      if (new_fault) begin
        quarantined <= 1;
        // The first fault is immutable, even after its CQ ACK. Faults
        // raised by STOP itself are returned in the independent STOP result.
        if (!quarantined && !fault_pending && !fault_live && !host_stop_fault && !stop_argument_fault) begin
          fault_pending <= 1;
          fault_reason<=host_stop_fault ? wd[5:0] : stop_argument_fault && stop_cause!=0 ? stop_cause : clock_fault_cpu ? 22 : 24;
        end
      end
      if (!bound || clearing || stop_config_clear) protected_context <= 0;
      if (cancel_tx || !bound) begin
        sealed_banks   <= 0;
        physical_valid <= 0;
      end
      if (word_write)
        case (aw)
          'h0d4:
          if (!bound || rx_reconfig_permit_cpu) begin
            binding_phy <= wd;
            four_pilots <= write_pilot4;
            is_ft2 <= write_rate_valid && (wd[31:8] == 1 || write_pilot4);
            selected_ft2_rate <= wd[7:0] == 4 ? 2'd2 : wd[7:0] == 2 ? 2'd1 : 2'd0;
            if (bound) physical_valid <= 0;
          end
          'h0d8:
          if(wd==1 && mode>=3 && link_profile_matches && (!MULTIRATE_RX || !rx_fast_exclusive_cpu) && !stop_available && !quarantined && clear_done && sec_initial_ready &&
          epoch_sync[1] && !clock_fault_cpu && tx_quiet && quiet_sync[1])
            bound <= 1;
          'h128: if (!bound && !stop_available && legal_mode) mode <= wd[2:0];
          'h210:
          if(!stop_busy && !stop_available && (wd[15:8]==0 || (wd[15:8]>=22 && wd[15:8]<=24)) && (wd[1:0]==1 || wd[1:0]==2)) begin
            stop_mode  <= wd[1:0];
            stop_cause <= wd[13:8];
            sw_faults  <= wd[31:16];
          end
          'h224:
          if (stop_busy && wd >= 22 && wd <= 24) begin
            stop_reason <= wd[5:0];
            stop_radio_timeout <= 1;
          end
          'h0b8: if (stop_available && wd == stop_ack) stop_available <= 0;
        endcase
      if (rx_timed_change_cpu) begin
        binding_phy <= rx_timed_target_cpu[0] ?
            (rx_timed_target_cpu[1] ? 32'h204 : 32'h104) : 32'h003;
        is_ft2 <= rx_timed_target_cpu[0];
        four_pilots <= rx_timed_target_cpu[1];
        selected_ft2_rate <= 2;
        // Only the waveform representation is stale. The directory and
        // payload RAM retain the original candidate, counter and ciphertext.
        physical_valid <= 0;
      end
      if (stop_busy && !schedule_pending) freeze <= 1;
      if (stop_busy) stop_observed <= stop_observed | stop_acks;
      if (start_stop) begin
        stop_config_clear <= 0;
        stop_observed <= 0;
        if (schedule_pending && !schedule_drained) begin
          schedule_pending  <= 0;
          schedule_rejected <= 1;
        end
        stop_radio_timeout <= 0;
        freeze <= !schedule_pending || !schedule_drained;
        keep_window <= event_live && action != 4;
        stop_token <= wd;
        stop_busy <= 1;
        stop_reason <= stop_cause != 0 ? stop_cause :
          (sw_faults >= 22 && sw_faults <= 24) ? sw_faults[5:0] :
          (sw_faults != 0 || quarantined) ? 6'd24 : 6'd0;
        stop_active <= event_live;
        stop_quarantine <= quarantined;
      end
      // CLEAR_SESSION removes configuration after the cut. Published receipts and
      // retained host frames remain available for their normal disposition.
      if (sec_global_issue && bound) freeze <= 1;
      if (SEC_SUBSYSTEM ? sec_global_issue : clear_at_stop && stop_drained && !stop_config_clear) begin
        context_valid <= 0;
        frame_valid <= 0;
        owner_slots <= 0;
        owner_clear <= RESIDENT || owner_hold;
        stop_config_clear <= 1;
        reset_schedule <= 1;
        schedule_bound <= 0;
        select_active_slot(3'd0);
        target <= 0;
      end
      if (sec_slot_issue) begin
        context_valid[sec_slot_clear_target] <= 0;
        protected_context[sec_slot_clear_target] <= 0;
        owner_slots[sec_slot_clear_target] <= 0;
        owner_only_erase <= 0;
        security_revoke <= 1;
        erase_target <= sec_slot_clear_target;
        erase_request <= !erase_request;
        for (bank = 0; bank < 2; bank = bank + 1)
        if (physical_slot[bank] == sec_slot_clear_target) physical_valid[bank] <= 0;
        if (active_slot_onehot[sec_slot_clear_target]) begin
          frame_valid <= 0;
          sealed_banks <= 0;
          cipher_word <= 0;
          bank_generation[0] <= 0;
          bank_generation[1] <= 0;
        end
      end
      if (sec_leaf_valid && sec_leaf_ready) protected_context[sec_commit_slot] <= 1;
      if (SEC_SUBSYSTEM && stop_config_clear && !stop_busy && !sec_revoke_valid) begin
        stop_config_clear <= 0;
        freeze <= 0;
      end
      if (stop_dma_drained && !stop_sampling &&
          ((stop_drained && sec_stop_done && (!clear_at_stop ||
           (stop_config_clear && !mirror_wiping && !owner_hold && !private_busy && !private_installed))) ||
           (stop_reason != 0 && !stop_quarantine) || host_stop_fault || clock_fault_cpu)) begin
        stop_snapshot_req <= !stop_snapshot_req;
        stop_sampling <= 1;
      end
      if (stop_sampling && (stop_snapshot_req == stop_ack_sync[1] || clock_fault_cpu)) begin
        stop_busy <= 0;
        stop_sampling <= 0;
        stop_available <= 1;
        stop_ack <= stop_token;
        stop_sample <= clock_fault_cpu ? snap_now_cpu[31:0] : stop_snapshot_src;
        stop_identity <= {complete_modifying ? command_token[15:0] : last_cmd, event_tag};
        stop_summary <= {
          5'd0,
          stop_quarantine,
          stop_active,
          keep_window,
          (stop_observed | stop_acks) & ((host_stop_fault || stop_radio_timeout) ? 8'hdf : 8'hff),
          7'd0,
          (clock_fault_cpu || stop_reason != 0 || host_stop_fault),
          host_stop_fault ? wd[5:0] : clock_fault_cpu ? 6'd22 : stop_reason,
          stop_mode
        };
      end
      if (schedule_write) begin
        if(PS_RETAINED_SCHEDULE && wd<CONTEXT_COUNT && bound && !schedule_pending &&
          !stop_inhibit && !busy_port && !sec_revoking[wd[2:0]] &&
          !instant_lock_slots && !instant_failed_slots[wd[2:0]] && fastlock_quiet &&
          !sec_privacy_fence && (!active_slot_onehot[wd[2:0]] || !schedule_bound)) begin
          target <= wd[2:0];
          snap_initial <= slot_initial[wd[2:0]];
          schedule_pending <= 1;
          schedule_rejected <= 0;
        end else schedule_rejected <= 1;
      end
      if (restore_keys && active_slot_onehot[key_slot]) begin
        restore_keys <= 0;
        schedule_pending <= 0;
      end
      // Send the destination timing with the same request as its binding.
      // It is stable through apply and restored to the outgoing slot on cancel.
      if (send_switch) reply_timing_cpu <= slot_timing[target];
      if (schedule_complete && RESIDENT && transfer_cancelled) begin
        reply_timing_cpu <= timing;
        restore_keys <= !active_slot_onehot[key_slot];
        schedule_pending <= !active_slot_onehot[key_slot];
        schedule_rejected <= 1;
        target <= active_slot;
      end else if (schedule_complete) begin
        if (RESIDENT && !active_slot_onehot[target]) begin
          for (bank = 0; bank < 2; bank = bank + 1) begin
            {frame_valid[bank],sealed_banks[bank],bank_tag[bank],bank_len[bank],bank_info[bank],
             bank_flags[bank],bank_secure[bank],bank_seed[bank],bank_sn[bank],bank_nesn[bank],
             bank_generation[bank]} <= restored_frames[bank*98+3+:94];
            bank_security_start[bank] <= restored_frames[bank*98+97];
            bank_wire_len[bank] <= restored_frames[bank*98+68+:11] +
              (restored_frames[bank*98+44] ? 11'd4 : 11'd0);
          end
        end
        if (target_owner_context && mode_lmac) owner_slots[target] <= 1;
        schedule_pending <= 0;
        schedule_bound   <= 1;
        // The switch ACK ends the drain window. The new slot and its public
        // parameters become visible together before any new frame is decoded.
        select_active_slot(target);
      end
      if (event_formatted) begin
        publish_event <= 1;
        publish_rx <= final_valid_cpu;
        needs_retire <= final_valid_cpu;
        slot_frame <= {final_obs_cpu[1][71], final_obs_cpu[0][71]} & final_valid_cpu;
        slot_released <= 0;
        slot_acked <= 0;
      end
      case (state)
        IDLE: begin
          if (end_request && !dma_port_owned) begin
            command_token <= wd;
            if (!bound) finish(2);
            else if (!bundle_retired || stop_available || stop_busy || schedule_pending ||
                     ring_count != 0 || fault_pending || new_fault)
              finish(3);
            else begin
              reset_schedule <= 1;
              begin_clear();
              end_session <= 1;
            end
          end else if (dma_transport_request && dma_transport_ready) begin
            dma_active_op <= dma_transport_op;
            case (dma_transport_op)
              1: begin
                command_token <= dma_sequence_id;
                request_bytes <= dma_request_bytes;
                {invalid_event, missed_submit} <= 0;
                word_index <= 0;
                loading_event <= 0;
                if (dma_sequence_id == 0 || dma_request_bytes > (RESIDENT ? 2068 : 2064)) finish(1);
                else state <= HEADER_READ;
              end
              2: begin
                time_token <= dma_sequence_id;
                explicit_time <= 1;
                snap_request <= !snap_request;
                state <= TIME_WAIT;
              end
              3: begin
                cursor <= oldest;
                ring_word <= 0;
                state <= RING_READ;
              end
              4, 5: begin
                rx_slot_index_cpu <= dma_slot_index;
                rx_slot_generation_cpu <= final_gen_cpu[dma_slot_index];
                rx_slot_op_cpu <= dma_transport_op == 4 ? 0 : 2;
                if (final_gen_cpu[dma_slot_index][15:0] != dma_slot_generation) finish(2);
                else state <= SLOT_ISSUE;
              end
              6: begin
                // RESULT_WAIT already captured this immutable head, so the
                // post-B ACK never needs a second BRAM lookup or ID search.
                if (found_kind != 1) begin
                  pop_result();
                  finish(0);
                end else if (found_frame) begin
                  rx_slot_index_cpu <= found_slot;
                  rx_slot_generation_cpu <= final_gen_cpu[found_slot];
                  rx_slot_op_cpu <= 1;
                  state <= SLOT_ISSUE;
                end else begin
                  pop_result();
                  retire_toggle <= !retire_toggle;
                  retire_mask <= found_slot ? 2'b10 : 2'b01;
                  state <= RETIRE_WAIT;
                end
              end
              default: finish(1);
            endcase
          end else if (time_request && !dma_port_owned) begin
            time_token <= wd;
            explicit_time <= 1;
            snap_request <= !snap_request;
            state <= TIME_WAIT;
          end else if (publish_event || (fault_pending && ring_count < 64 && !event_live)) begin
            kind  <= publish_event ? 0 : 2;
            state <= PUBLISH_FIND;
          end
        end
        COMMAND_COMPLETE: begin
          code <= command_result;
          dma_active_op <= 0;
          if (dma_active_op <= 1) command_ack <= command_token;
          if (complete_modifying && dma_active_op == 1) last_cmd <= command_token[15:0];
          state <= IDLE;
        end
        HEADER_READ: state <= HEADER_SAVE;
        HEADER_SAVE: begin
          if (word_index == 9 || word_index + 1 == request_bytes[11:2]) begin
            state <= descriptor[0] == EVENT_MAGIC ? HEADER_GUARD : DECODE;
          end else begin
            word_index <= word_index + 1'b1;
            state <= HEADER_READ;
          end
        end
        HEADER_GUARD: state <= DECODE;
        DECODE: begin
          if (!bound) finish(2);
          else if (resident_mode && schedule_pending && control && (opcode == 1 || opcode == 2))
            finish(3);
          else if (!control && (stop_inhibit || instant_block_cpu)) finish(6);
          else if (instant_ingress_fenced && !control) finish(3);
          else if (instant_lock_slots && descriptor[0] == CONTEXT_MAGIC) finish(3);
          else if (!control && (event_live || schedule_pending)) finish(3);
          else
            case (descriptor[0])
              SECURITY_MAGIC: finish(4);
              CONTEXT_MAGIC: begin
                if ((request_bytes != 32 &&
                      !(SEC_SUBSYSTEM && mode_bidir && request_bytes == 40 &&
                        active_slot_onehot[ctx_slot] && !context_valid[ctx_slot] &&
                        !owner_slots[ctx_slot] && !flags[8] && !flags[7] &&
                        descriptor[3][23:0] != 24'hffffff)) ||
                    ctx_slot >= CONTEXT_COUNT || identity[15:0] == 0 ||
                descriptor[7][15:0]==0 || !descriptor[7][16] ||
                (SEC_SUBSYSTEM ? (|flags[31:13] || flags[12:11] == 3) : |flags[31:10]) ||
                (bound_ft1_a2_16 && flags[4:3] != 0) ||
                (bound_ft2 && (flags[4:3] != 0 || descriptor[5][31:16] != 16'd2000 ||
                 (descriptor[5][15:0] != 0 && descriptor[5][15:0] != 16'd2000))))
                  finish(1);
                else if (flags[8] && (!private_enabled || ctx_slot != private_slot ||
                      identity[15:0] != slot_conn[ctx_slot]))
                  finish(4);
                else if (sec_context_duplicate) finish(2);
                else if (SEC_SUBSYSTEM && sec_privacy_fence) finish(3);
                else if (!flags[8] &&
                         (protected_context[ctx_slot] || (private_installed && ctx_slot == private_slot)))
                  finish(2);
                else if(flags[7] && (!owner_slots[ctx_slot] || slot_conn[ctx_slot]!=identity[15:0]))
                  finish(2);
                else if (active_slot_onehot[ctx_slot] && (needs_retire != 0 || frame_valid != 0))
                  finish(3);
                else if (flags[9] && !active_slot_onehot[ctx_slot]) finish(2);
                else if((context_valid[ctx_slot] || owner_slots[ctx_slot]) && slot_conn[ctx_slot]!=identity[15:0])
                  finish(2);
                else begin
                  explicit_time <= 0;
                  snap_request <= !snap_request;
                  state <= TIME_WAIT;
                end
              end
              FRAME_MAGIC: begin
                if (SEC_SUBSYSTEM && sec_privacy_fence) finish(3);
                else if ((request_bytes!=16+{frame_words,2'b00} &&
                  !(resident_mode && request_bytes==20+{frame_words,2'b00} &&
                    active_slot_onehot[flags[10:8]] && descriptor[4]!=0)) ||
                 (MULTIRATE_LINK && bound_rate != 0 && (flags[1] == access16 || (staged_length > 255 && !long_data))) || !frame_encoding_ok || !active_context_valid ||
                 identity[15:0]==0 || identity[26:16]>active_max_tx_wire ||
                 (staged_secure && (staged_length > (long_data ? 11'd1520 : 11'd251) || mic_length > active_max_tx_wire)) || flags[2]!=active_crc_mode[1] || |flags[31:11] || (request_bytes==16+{frame_words,2'b00} && |flags[10:8]) || |identity[31:27] ||
                 flags[3]!=(flags[1] && identity[26:16]==0))
                  finish(1);
                else if (frame_valid[flags[0]] && bank_tag[flags[0]] == identity[15:0] &&
                         request_bytes==20+{frame_words,2'b00} && bank_generation[flags[0]]!=descriptor[4])
                  finish(2);
                else if (frame_valid[!flags[0]] && bank_tag[!flags[0]] == identity[15:0]) finish(2);
                else if (frame_valid[flags[0]] || tx_held[flags[0]]) finish(3);
                else begin
                  extended_frame <= request_bytes == 20 + {frame_words, 2'b00};
                  bank_generation[flags[0]] <= request_bytes==20+{frame_words,2'b00} ? descriptor[4] : 1;
                  physical_valid[flags[0]] <= 0;
                  load_bank <= flags[0];
                  bank_tag[flags[0]] <= identity[15:0];
                  bank_len[flags[0]] <= identity[26:16];
                  bank_secure[flags[0]] <= staged_secure;
                  bank_security_start[flags[0]] <= 0;
                  bank_wire_len[flags[0]] <= staged_secure ? mic_length[10:0] : staged_length;
                  bank_info[flags[0]] <= staged_secure ? {mic_length[10:0], descriptor[3][8:0]} : descriptor[3][19:0];
                  bank_flags[flags[0]] <= flags[3:1];
                  bank_seed[flags[0]] <= 7'd1;
                  state <= tx_lmac_mode ? FRAME_OFFER : BANK_LOAD;
                end
              end
              EVENT_MAGIC: begin
                if (SEC_SUBSYSTEM && sec_privacy_fence) finish(3);
                else if (flags[13] != fastlock_owned || (flags[13] && !fastlock_ready)) finish(8);
                else if (instant_old_event || !instant_new_event || request_bytes!=40 || |flags[15:14] || (flags[12] && timing[15:0]==0) || flags[31:16]==0 || !active_slot_onehot[ctx_slot] ||
                !active_context_valid || request_action==0 || request_action>4 ||
                (mode==4 && request_action!=3) || ((mode==3 || access16) && request_action==2) ||
                (tx_lmac_mode && request_action!=3 && !flags[10]) ||
                (request_action!=4 && flags[8]!=active_crc_mode[0]) ||
                (request_action!=3 && !tx_found) ||
                (flags[11] && !look_found) ||
                (long_resident && request_action != 3 && !long_profile) ||
                (bound_ft2 && (!link_profile_matches || active_lid != rx_ft2_lid_cpu ||
                 (request_action == 2 && !flags[12] && descriptor[6] != 0))) ||
                (!bound_ft2 && !link_profile_matches) ||
                (request_action!=4 && (!mod_le32(
                        descriptor[4], descriptor[5]
                    ) || !mod_le32(
                        descriptor[5], descriptor[8]
                    ) || !mod_le32(
                        guarded_submit, descriptor[4]
                    ))) || ((request_action == 1 || request_action == 4) && !mod_le32(
                        guarded_submit, descriptor[6]
                    ))) begin
                  invalid_event <= 1'b1;
                  finish(1);
                end else if (needs_retire != 0 || ring_count > 61) finish(3);
                else if (!sec_aes_idle) state <= EVENT_AES_FENCE;
                else begin
                  explicit_time <= 0;
                  snap_request <= !snap_request;
                  state <= TIME_WAIT;
                end
              end
              CONTROL_MAGIC: begin
                if (request_bytes != 16 || |flags[31:14]) finish(1);
                else
                  case (opcode)
                    1:
                    if(flags[10:8]>=CONTEXT_COUNT || !context_valid[flags[10:8]] ||
                    context_tag[flags[10:8]]!=identity[15:0])
                      finish(2);
                    else if (instant_lock_slots || instant_block_cpu || !bundle_retired || (schedule_pending && (resident_mode || !active_slot_onehot[flags[10:8]])) ||
                             (frame_valid != 0 && !(resident_mode && protected_context[flags[10:8]])))
                      finish(3);
                    else begin
                      context_valid[flags[10:8]] <= 0;
                      if (private_installed && flags[10:8] == private_slot &&
                          !protected_context[private_slot])
                        finish(0);
                      else if (protected_context[flags[10:8]] || (resident_mode && !schedule_pending)) begin
                        protected_context[flags[10:8]] <= 0;
                        owner_only_erase <= 0;
                        security_revoke <= 1;
                        erase_target <= flags[10:8];
                        erase_request <= !erase_request;
                        owner_slots[flags[10:8]] <= 0;
                        for (bank = 0; bank < 2; bank = bank + 1)
                        if (physical_slot[bank] == flags[10:8]) physical_valid[bank] <= 0;
                        if (active_slot_onehot[flags[10:8]]) begin
                          frame_valid <= 0;
                          sealed_banks <= 0;
                          cipher_word <= 0;
                          bank_generation[0] <= 0;
                          bank_generation[1] <= 0;
                        end
                        security_revoke_wait <= 1;
                        context_release <= 1;
                        owner_clear <= !RESIDENT && releasing_last && owner_hold;
                        state <= CLEAR_WAIT;
                      end else if (releasing_last && owner_hold) begin
                        owner_clear <= 1;
                        context_release <= 1;
                        state <= CLEAR_WAIT;
                      end else finish(0);
                    end
                    2:
                    if (!frame_valid[flags[11]] || bank_tag[flags[11]] != identity[15:0]) finish(2);
                    else if (event_live || tx_held[flags[11]]) finish(3);
                    else begin
                      frame_valid[flags[11]] <= 0;
                      finish(0);
                    end
                    3:
                    if (!event_live || event_tag != identity[15:0]) finish(2);
                    else begin
                      cancel_event <= 1;
                      finish(0);
                    end
                    default: finish(4);
                  endcase
              end
              default:        finish(1);
            endcase
        end
        TIME_WAIT: if (capture_time) state <= TIME_CAPTURE;
        TIME_CAPTURE: begin
          if (explicit_time) begin
            word_index <= 0;
            state <= TIME_COPY;
          end else if (!snap_flags_cpu[2] || !snap_flags_cpu[0] || clock_fault_cpu) finish(2);
          else if (stop_inhibit) finish(6);
          else if (descriptor[0] == CONTEXT_MAGIC && sec_slot_issue &&
                   ctx_slot == sec_slot_clear_target) begin
            finish(6);
          end else if (descriptor[0] == CONTEXT_MAGIC) begin
            protected_context[ctx_slot] <= SECURITY_ENABLED && flags[8];
            context_valid[ctx_slot] <= 1;
            slot_conn[ctx_slot] <= identity[15:0];
            context_tag[ctx_slot] <= descriptor[7][15:0];
            slot_lid[ctx_slot] <= descriptor[3][23:0];
            slot_broadcast[ctx_slot] <= &descriptor[3][23:0];
            slot_crc[ctx_slot] <= descriptor[4];
            slot_timing[ctx_slot] <= descriptor[5];
            slot_initial[ctx_slot] <= flags[6:5];
            slot_crc_mode[ctx_slot] <= flags[4:3];
            max_tx_wire[ctx_slot] <= descriptor[6][31:16];
            // The owner may start on the next edge, so bypass the table write
            // for the active slot and publish its context and fields together.
            if (active_slot_onehot[ctx_slot]) begin
              active_conn16 <= identity[15:0];
              active_lid <= descriptor[3][23:0];
              active_crc <= descriptor[4];
              timing <= descriptor[5];
              reply_timing_cpu <= descriptor[5];
              initial_bits <= flags[6:5];
              active_crc_mode <= flags[4:3];
              active_max_tx_wire <= descriptor[6][31:16];
            end
            if (active_slot_onehot[ctx_slot] && mode_lmac &&
                !(a1_without_owner && descriptor[3][23:0] == 24'hffffff)) begin
              if (schedule_bound && !flags[8]) begin
                schedule_pending <= 1;
                target <= ctx_slot;
                snap_initial <= flags[6:5];
              end
              state <= CONTEXT_WAIT;
            end else finish(0);
          end else state <= EVENT_CHECK;
        end
        TIME_COPY:
        if (word_index == 9) begin
          dma_active_op <= 0;
          time_ack <= time_token;
          state <= IDLE;
        end else word_index <= word_index + 1'b1;
        CONTEXT_WAIT:
        if (stop_inhibit) finish(6);
        else if (owner_failed) begin
          protected_context[active_slot] <= 0;
          if (flags[7]) finish(2);
          else begin
            context_valid[active_slot] <= 0;
            if (resident_mode) begin
              owner_only_erase <= 1;
              security_revoke <= 1;
              security_revoke_wait <= 1;
              erase_target <= active_slot;
              erase_request <= !erase_request;
              owner_slots[active_slot] <= 0;
            end else owner_clear <= 1;
            context_fail_release <= 1;
            context_release <= 1;
            state <= CLEAR_WAIT;
          end
        end else if (!schedule_pending && owner_ready && owner_ready_sync[1]) begin
          owner_slots[active_slot] <= 1;
          finish(0);
        end
        EVENT_AES_FENCE:
        if (stop_inhibit) finish(6);
        else if (sec_aes_idle) begin
          explicit_time <= 0;
          snap_request <= !snap_request;
          state <= TIME_WAIT;
        end
        EVENT_CHECK:
        if (stop_inhibit || instant_block_cpu) finish(6);
        else if ((instant_first_event && snap_now_cpu >= instant_first_start) || !mod_le32(
                snap_now_cpu[31:0], descriptor[7]
            )) begin
          missed_submit <= 1'b1;
          finish(8);
        end else begin
          accepted <= snap_now_cpu[31:0];
          event_base <= snap_base_cpu[31:0];
          event_epoch <= snap_epoch_cpu[15:0];
          origin_relative <= snap_relative_cpu;
          win_open <= open_relative;
          win_last <= last_relative;
          target_time <= request_action == 2 ? descriptor[6] : target_relative;
          event_end <= end_relative;
          prepare_limit <= prepare_deadline;
          action <= request_action;
          event_options <= flags[12:6];
          pre <= descriptor[9][31:16];
          rx_seed <= identity[6:0];
          tx_seed <= identity[22:16];
          primary_bank <= tx_bank_match;
          load_bank <= tx_bank_match;
          lookahead <= flags[11];
          second_bank <= 0;
          loading_event <= 1;
          state <= EVENT_PREP;
        end
        EVENT_PREP:
        if (stop_inhibit || instant_block_cpu) finish(6);
        else if (action == 3) launch_event();
        else if (!physical_hit || !sealed_banks[load_bank] ||
                 (!event_whitening && bank_seed[load_bank] != tx_seed)) begin
          bank_seed[load_bank] <= tx_seed;
          state <= BANK_LOAD;
        end else if (lookahead && !second_bank) begin
          second_bank <= 1;
          load_bank   <= !load_bank;
        end else launch_event();
        FRAME_OFFER:
        if (stop_inhibit) finish(6);
        else if (secure_offer) begin
          if (secure_offer_ready) begin
            byte_index <= 0;
            state <= SEAL_READ;
          end
        end else if (tx_owner_ready) state <= OFFER_WAIT;
        SEAL_READ, SEAL_SEND, SEAL_WAIT:
        if (secure_offer_done) begin
          if (stop_inhibit) begin
            if (crypto_tx_idle) finish(6);
          end else if (secure_offer_failed) finish(3);
          else begin
            bank_sn[load_bank] <= secure_offer_sn;
            bank_nesn[load_bank] <= secure_offer_nesn;
            state <= BANK_LOAD;
          end
        end else if (stop_inhibit && crypto_tx_idle) finish(6);
        else if (state == SEAL_READ) state <= SEAL_SEND;
        else if (state == SEAL_SEND && sec_byte_ready) begin
          byte_index <= byte_index + 1'b1;
          state <= byte_index + 1'b1 == plain_length ? SEAL_WAIT : SEAL_READ;
        end
        CIPHER_READ:
        if (stop_inhibit && crypto_tx_idle) finish(6);
        else if (sec_read_ready) state <= CIPHER_CAPTURE;
        CIPHER_CAPTURE:
        if (sec_read_valid) begin
          if (stop_inhibit) finish(6);
          else if (secure_offer_failed) finish(3);
          else begin
            if (byte_index[1:0] == 0) cipher_word <= {24'd0, sec_read_data};
            else cipher_word[byte_index[1:0]*8+:8] <= sec_read_data;
            state <= PAYLOAD_SEND;
          end
        end else if (stop_inhibit && crypto_tx_idle) finish(6);
        OFFER_WAIT:
        if (tx_owner_done) begin
          if (stop_inhibit) finish(6);
          else if (tx_owner_failed) finish(3);
          else begin
            bank_sn[load_bank] <= offered_sn;
            bank_nesn[load_bank] <= offered_nesn;
            state <= BANK_LOAD;
          end
        end
        BANK_LOAD:
        if (load_ready) begin
          physical_valid[load_bank] <= 0;
          byte_index <= 0;
          state <= length == 0 ? PREPARE : secure_offer && !loading_event ? CIPHER_READ : PAYLOAD_READ;
        end
        PAYLOAD_READ: state <= PAYLOAD_SEND;
        PAYLOAD_SEND:
        if (byte_ready) begin
          if (!loading_event && !secure_offer && byte_index == 0 && connected &&
              plain_length == 3 && raw_info[1:0] == 3)
            bank_security_start[load_bank] <= payload_data[23:0] == 24'h000006;
          if (byte_index + 1'b1 == length) state <= PREPARE;
          else begin
            byte_index <= byte_index + 1'b1;
            if (secure_offer && !loading_event) state <= CIPHER_READ;
            else if (&byte_index[1:0]) state <= PAYLOAD_READ;
          end
        end
        PREPARE: if (prepare_ready) state <= BANK_WAIT;
        BANK_WAIT:
        if (prepared) begin
          physical_valid[load_bank] <= 1;
          physical_slot[load_bank] <= active_slot;
          physical_tag[load_bank] <= bank_tag[load_bank];
          physical_generation[load_bank] <= bank_generation[load_bank];
          physical_seed[load_bank] <= bank_seed[load_bank];
          sealed_banks[load_bank] <= 1;
          if (loading_event) state <= EVENT_PREP;
          else if (tx_lmac_mode) state <= OWNER_PREPARE;
          else begin
            frame_valid[load_bank] <= 1;
            finish(0);
          end
        end
        OWNER_PREPARE: if (tx_owner_ready) state <= OWNER_WAIT;
        OWNER_WAIT:
        if (tx_owner_done) begin
          if (!tx_owner_failed) frame_valid[load_bank] <= 1;
          finish(tx_owner_failed ? 3 : 0);
        end


        PUBLISH_FIND: begin
          cursor <= producer;
          ring_word <= 0;
          state <= PUBLISH_WORD;
        end
        PUBLISH_WORD, PUBLISH_CTR:
        if (!publish_complete) begin
          if (state == PUBLISH_CTR) ctr_word <= ctr_word + 1'b1;
          else if (ring_word == 7) begin
            ctr_word <= 0;
            state <= PUBLISH_CTR;
          end else ring_word <= ring_word + 1'b1;
        end else begin
          producer <= producer + 1'b1;
          // A live sequence is one of at most 64 consecutive nonzero
          // numbers. In-order removal guarantees no alias across 65535 -> 1.
          next_seq <= (&next_seq) ? 16'd1 : next_seq + 1'b1;
          if (kind == 1) rx_count <= rx_count + 1'b1;
          else nonrx_count <= nonrx_count + 1'b1;
          if (kind == 2) begin
            fault_live <= 1;
            fault_pending <= 0;
            state <= IDLE;
          end else begin
            if (kind == 1) publish_rx[obs_slot] <= 0;
            state <= PUBLISH_NEXT;
          end
        end
        PUBLISH_NEXT:
        if (publish_rx != 0) begin
          kind <= 1;
          obs_slot <= !publish_rx[0];
          state <= PUBLISH_FIND;
        end else begin
          publish_event <= 0;
          event_live <= 0;
          event_terminal <= 1;
          state <= IDLE;
        end
        RING_READ: state <= RING_COPY;
        RING_COPY: begin
          if (ring_word == 0) begin
            found_kind  <= ring_q[27:26];
            found_frame <= ring_q[28];
            found_event <= ring_q[15:0];
          end
          if (ring_word == 6) found_slot <= ring_q[31];
          if (ring_word == 7) begin
            if (SECURITY_ENABLED) begin
              ctr_word <= 0;
              state <= CTR_READ;
            end else begin
              finish(0);
            end
          end else begin
            ring_word <= ring_word + 1'b1;
            state <= RING_READ;
          end
        end
        CTR_READ:  state <= CTR_COPY;
        CTR_COPY:
        if (ctr_word == 2) begin
          finish(0);
        end else begin
          ctr_word <= ctr_word + 1'b1;
          state <= CTR_READ;
        end
        SLOT_ISSUE: begin
          rx_slot_request_cpu <= !rx_slot_request_cpu;
          state <= SLOT_WAIT;
        end
        SLOT_WAIT:
        if (rx_slot_ack_cpu == rx_slot_request_cpu) begin
          if (rx_slot_op_cpu < 3 && rx_slot_code_cpu != 0) begin
            if (clearing) begin
              clearing <= 0;
              quarantined <= 1;
            end
            finish(rx_slot_code_cpu == 1 ? 2 : 3);
          end else
            case (rx_slot_op_cpu)
              0: begin
                word_index <= 0;
                state <= SLOT_HEADER;
              end
              1, 2: begin
                if (rx_slot_op_cpu == 1) begin
                  slot_acked[rx_slot_index_cpu] <= 1;
                  if (!clearing) pop_result();
                end else slot_released[rx_slot_index_cpu] <= 1;
                rx_slot_op_cpu <= 3;
                state <= SLOT_ISSUE;
              end
              3: begin
                rx_slot_op_cpu <= 4;
                state <= SLOT_ISSUE;
              end
              default: state <= SLOT_FINAL;
            endcase
        end
        SLOT_FINAL:
        if (slot_acked[rx_slot_index_cpu] && slot_released[rx_slot_index_cpu]) begin
          retire_mask <= host_mask;
          retire_toggle <= !retire_toggle;
          state <= RETIRE_WAIT;
        end else if (clearing) state <= CLEAR_SLOTS;
        else finish(0);
        SLOT_HEADER:
        if (word_index == 3) begin
          copy_index <= 0;
          if (copy_words == 0) begin
            finish(0);
          end else state <= SLOT_READ;
        end else word_index <= word_index + 1'b1;
        SLOT_READ: state <= SLOT_COPY;
        SLOT_COPY:
        if (next_copy_index == copy_words) begin
          finish(0);
        end else begin
          copy_index <= next_copy_index[8:0];
          state <= SLOT_READ;
        end
        RETIRE_WAIT:
        if (retire_return[1] == retire_toggle) begin
          if (retire_failed) begin
            quarantined <= 1;
            clearing <= 0;
            finish(8);
          end else begin
            needs_retire <= needs_retire & ~retire_mask;
            slot_frame   <= slot_frame & ~retire_mask;
            if (clearing) state <= CLEAR_SLOTS;
            else finish(0);
          end
        end
        CLEAR_SLOTS:
        if (clear_remaining != 0) begin
          rx_slot_index_cpu <= !clear_remaining[0];
          rx_slot_generation_cpu <= final_gen_cpu[!clear_remaining[0]];
          rx_slot_op_cpu <= slot_acked[!clear_remaining[0]] ? 2 : 1;
          state <= SLOT_ISSUE;
        end else if (needs_retire != 0) begin
          retire_mask <= needs_retire;
          retire_toggle <= !retire_toggle;
          state <= RETIRE_WAIT;
        end else begin
          // END_SESSION owns the unsubmitted TX candidates once all receipts
          // and RX reservations retire. Release their pins before key erasure
          // waits for an idle datapath; live transmission still gates CLEAR_WAIT.
          frame_valid <= 0;
          cipher_word <= 0;
          context_valid <= 0;
          owner_clear <= RESIDENT || owner_hold;
          state <= CLEAR_OWNER;
        end
        CLEAR_OWNER: begin
          bound <= 0;
          state <= CLEAR_WAIT;
        end
        CLEAR_WAIT:
        if (RESIDENT && security_revoke_wait) begin
          if (erase_complete && !(SEC_SUBSYSTEM && (sec_revoke_valid || sec_revoking[erase_target]))) begin
            security_revoke_wait <= 0;
            context_fail_release <= 0;
            finish(owner_only_erase ? 4'd2 : 4'd0);
          end
        end else if ((!end_session || sec_stop_done) && (!RESIDENT || !mirror_wiping) &&
                     !owner_hold && !private_busy && (!(clearing || security_revoke_wait) || !private_installed) &&
                     tx_quiet && quiet_sync[1]) begin
          if (context_release && !clearing) begin
            security_revoke_wait <= 0;
            context_fail_release <= 0;
            owner_slots <= 0;
            if (!schedule_pending) begin
              reset_schedule <= 1;
              schedule_bound <= 0;
              select_active_slot(3'd0);
              target <= 0;
            end
            finish(context_fail_release ? 4'd2 : 4'd0);
          end else begin
            bound <= 0;
            stop_config_clear <= 0;
            context_valid <= 0;
            owner_slots <= 0;
            frame_valid <= 0;
            freeze <= 0;
            clear_done <= 1;
            clearing <= 0;
            event_live <= 0;
            event_released <= 0;
            event_terminal <= 0;
            oldest <= 0;
            producer <= 0;
            nonrx_count <= 0;
            rx_count <= 0;
            fault_pending <= 0;
            fault_live <= 0;
            quarantined <= 0;
            schedule_bound <= 0;
            schedule_rejected <= 0;
            select_active_slot(3'd0);
            target <= 0;
            // A fresh binding may STOP before submitting its first EVENT.
            event_tag <= 0;
            last_cmd <= 0;
            state <= IDLE;
            if (end_session) begin
              end_session <= 0;
              finish(0);
            end
          end
        end
      endcase
      if(reject && (state==PAYLOAD_READ || state==PAYLOAD_SEND || state==PREPARE || state==BANK_WAIT))
        finish(1);
    end
  end
  if (SECURITY_ENABLED) begin : keys
    reg [63:0] session, epoch;
    reg [31:0] profile_gen;
    wire [127:0] rx_key, tx_key;
    wire [63:0] rx_iv, tx_iv;
    wire [38:0] rx_counter, tx_counter;
    wire rx_direction, tx_direction;
    wire [95:0] reference;
    // Scope words can change only before BIND. Cache their nonzero tests at
    // the same edge as the word writes to keep them off the revocation path.
    reg  [ 4:0] scope_word_set;
    assign sec_scope_bound = (|scope_word_set[1:0]) && (|scope_word_set[3:2]) && scope_word_set[4];
    always @(posedge s_axi_aclk) begin
      if (!s_axi_aresetn) begin
        session <= 0;
        epoch <= 0;
        profile_gen <= 0;
        scope_word_set <= 0;
      end else if (word_write && !bound && !owner_hold)
        case (aw)
          'h0c0: begin
            session[31:0] <= wd;
            scope_word_set[0] <= wd_nonzero;
          end
          'h0c4: begin
            session[63:32] <= wd;
            scope_word_set[1] <= wd_nonzero;
          end
          'h0c8: begin
            epoch[31:0] <= wd;
            scope_word_set[2] <= wd_nonzero;
          end
          'h0cc: begin
            epoch[63:32] <= wd;
            scope_word_set[3] <= wd_nonzero;
          end
          'h0d0: begin
            profile_gen <= wd;
            scope_word_set[4] <= wd_nonzero;
          end
        endcase
    end
    if (SEC_SUBSYSTEM) begin : direct
      wire bank_busy, bank_revoking;
      assign private_busy = bank_busy || bank_revoking;
      assign private_command_busy = bank_revoking;
      sle_io_security #(
          .CONNECTION_WIDTH(16)
      ) lifecycle (
          .clk(s_axi_aclk),
          .resetn(s_axi_aresetn),
          .bound(bound),
          .session_id(session),
          .epoch(epoch),
          .profile_gen(profile_gen),
          .context_valid(context_valid[key_slot]),
          .context_connection_id(slot_conn[key_slot]),
          .commit_valid(sec_leaf_valid),
          .commit_ready(sec_leaf_ready),
          .commit_slot(sec_commit_slot),
          .commit_key(sec_commit_key),
          .commit_iv(sec_commit_iv),
          .commit_handle(sec_commit_handle),
          .commit_connection(sec_commit_binding[15:0]),
          .commit_rx_counter(sec_commit_rx_counter),
          .commit_tx_counter(sec_commit_tx_counter),
          .commit_tx_direction(sec_commit_tx_direction),
          .context_switch_valid(restore_keys || select_keys || (schedule_bind && key_slot != target)),
          .context_switch_idle(1'b1),
          .context_switch_slot(target),
          .context_switch_ready(keys_ready),
          .selected_slot(key_slot),
          .erase_slot(security_revoke && !owner_only_erase),
          .erase_target(erase_target),
          .quiesce(stop_inhibit),
          .destroy(session_destroy),
          .datapath_idle(crypto_tx_idle && !event_live && tx_quiet &&
                        (!sec_leaf_valid || security_frames_ready || !active_slot_onehot[sec_commit_slot])),
          .clear_done(),
          .revoke_pending(bank_revoking),
          .bank_busy(bank_busy),
          .installed(private_installed),
          .enabled(private_enabled),
          .security_ref(reference),
          .rx_key(rx_key),
          .tx_key(tx_key),
          .rx_iv(rx_iv),
          .tx_iv(tx_iv),
          .initial_rx_counter(rx_counter),
          .initial_tx_counter(tx_counter),
          .rx_direction(rx_direction),
          .tx_direction(tx_direction)
      );
    end
    assign private_context = {
      protected_context[key_slot] && private_enabled,
      profile_gen,
      epoch,
      session,
      reference,
      tx_direction,
      rx_direction,
      tx_counter,
      rx_counter,
      64'd0,
      rx_iv,
      128'd0,
      rx_key
    };
  end else begin
    assign {key_slot, keys_ready, private_command_busy, sec_leaf_ready, sec_scope_bound} = 0;
    assign {private_context, private_busy, private_installed, private_enabled} = 0;

  end

  if (SEC_SUBSYSTEM) begin : security_subsystem
    reg binding_live;
    reg [47:0] binding_generation;
    reg binding_saturated;
    reg [1:0] sk_mode[0:7];
    reg [7:0] tx_direction;
    // One event writes both directions. COMMIT is the only reader and
    // fetches one direction per clock while its slot is held stable.
    (* ram_style = "distributed" *) reg [38:0] rx_snapshots[0:7], tx_snapshots[0:7];
    reg [7:0] snapshot_valid, snapshot_dirty;
    reg [2:0] wipe_slot;
    wire store_snapshot = event_formatted && active_context_valid;
    wire [7:0] stale_snapshot = snapshot_dirty & ~(snapshot_valid & context_valid);
    wire wipe_snapshot = !store_snapshot && stale_snapshot[wipe_slot];
    wire [2:0] snapshot_address = store_snapshot ? active_slot : wipe_slot;
    always @(posedge s_axi_aclk) begin
      if (store_snapshot || wipe_snapshot) begin
        rx_snapshots[snapshot_address] <= store_snapshot ? final_counters_cpu[38:0] : 39'd0;
        tx_snapshots[snapshot_address] <= store_snapshot ? final_counters_cpu[78:40] : 39'd0;
      end
      if (!s_axi_aresetn) begin
        snapshot_valid <= 0;
        snapshot_dirty <= 8'hff;
        wipe_slot <= 0;
      end else begin
        snapshot_valid <= snapshot_valid & context_valid;
        if (!store_snapshot) wipe_slot <= wipe_slot + 1'b1;
        if (store_snapshot) begin
          snapshot_valid[active_slot] <= 1;
          snapshot_dirty[active_slot] <= 1;
        end else if (wipe_snapshot) snapshot_dirty[wipe_slot] <= 0;
      end
    end

    reg [1:0] counter_phase;
    reg [38:0] counter_word, saved_rx_counter;
    wire refreshing = store_snapshot && active_slot_onehot[sec_commit_slot];
    always @(posedge s_axi_aclk) begin
      if (!s_axi_aresetn || !sec_commit_valid || refreshing) begin
        counter_phase <= 0;
        counter_word <= 0;
        saved_rx_counter <= 0;
      end else if (counter_phase != 2) begin
        counter_word <= counter_phase == 0 ? rx_snapshots[sec_commit_slot] :
                                             tx_snapshots[sec_commit_slot];
        if (counter_phase == 1) saved_rx_counter <= counter_word;
        counter_phase <= counter_phase + 1'b1;
      end
    end
    wire have_snapshot = snapshot_valid[sec_commit_slot] && context_valid[sec_commit_slot];
    wire counters_ready = !refreshing && (!have_snapshot || counter_phase == 2);
    wire [511:0] slot_binding;
    wire [15:0] slot_sk_mode;
    wire [7:0] slot_bound, duplicate_connection;
    reg [7:0] seen_context;
    assign sec_context_duplicate = |duplicate_connection;
    // A BIND locks the session, epoch and profile. The binding generation
    // identifies that scope; CONTEXT supplies the connection within it.
    reg active_installed, commit_ack, revoke_issued, revoke_scope_all;
    reg slot_clear_pending;
    reg [2:0] slot_clear_target;
    wire revoke_current = revoke_issued && sec_revoke_all == revoke_scope_all;
    wire sec_drained = !bound || (!event_live && !schedule_pending && crypto_tx_idle &&
        tx_quiet && quiet_sync[1] && coord_idle);
    assign sec_initial_ready = !sec_revoke_valid;
    // STOP has already frozen admission and drained the event/PHY queues.
    // A retained ciphertext bank can keep source quiet low until DESTROY.
    // Start its erase here; vault scrub and STOP ACK still require their
    // separate post-DESTROY drain, key-bank and source acknowledgements.
    wire stop_erase_ready = stop_drained && crypto_tx_idle && coord_idle;
    assign sec_global_issue = sec_revoke_valid && sec_revoke_all && !revoke_current &&
                              (stop_busy ? stop_erase_ready : sec_drained);
    wire capture_slot_clear = sec_revoke_valid && !sec_revoke_all && !revoke_current &&
        !slot_clear_pending &&
        sec_drained && !mirror_wiping && erase_return[1] == erase_request;
    assign sec_slot_issue = slot_clear_pending && sec_revoke_valid && !sec_revoke_all;
    assign sec_slot_clear_target = slot_clear_target;
    wire counters_cleared = sec_revoke_all ? snapshot_dirty == 0 : !snapshot_dirty[sec_revoke_slot];
    wire data_cleared = revoke_current && counters_cleared &&
        (sec_revoke_all ? !owner_hold && !private_busy && !private_installed && !mirror_wiping &&
                           quiet_sync[1] : erase_complete);
    for (genvar slot = 0; slot < 8; slot = slot + 1) begin : bind_slot
      assign slot_binding[slot*64+:64] = {binding_generation, slot_conn[slot]};
      assign slot_sk_mode[slot*2+:2] = sk_mode[slot];
      assign duplicate_connection[slot] = seen_context[slot] && slot != ctx_slot &&
          slot_conn[slot] == identity[15:0];
      assign slot_bound[slot] = bound && binding_live && !binding_saturated && mode_bidir &&
          sec_scope_bound && !quarantined && context_valid[slot] && !slot_broadcast[slot] &&
          !(active_slot_onehot[slot] && owner_failed);
      always @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn || !bound) seen_context[slot] <= 0;
        else if (context_valid[slot]) seen_context[slot] <= 1;
        if (state == TIME_CAPTURE && !explicit_time &&
            snap_flags_cpu[2] && snap_flags_cpu[0] && !clock_fault_cpu &&
            descriptor[0] == CONTEXT_MAGIC && ctx_slot == slot && !context_valid[slot]) begin
          sk_mode[slot] <= flags[12:11];
          tx_direction[slot] <= flags[10];
        end
      end
    end
    always @(posedge s_axi_aclk) begin
      if (!s_axi_aresetn) begin
        binding_live <= 0;
        binding_generation <= 0;
        binding_saturated <= 0;
        active_installed <= 0;
        commit_ack <= 0;
        revoke_issued <= 0;
        revoke_scope_all <= 0;
        slot_clear_pending <= 0;
        slot_clear_target <= 0;
      end else begin
        binding_live <= bound;
        if (bound && !binding_live && !binding_saturated) begin
          binding_generation <= binding_generation + 1'b1;
          // The terminal increment sets both the generation and its fence.
          binding_saturated  <= (&binding_generation[47:1]) && !binding_generation[0];
        end
        slot_clear_pending <= capture_slot_clear;
        if (capture_slot_clear) slot_clear_target <= sec_revoke_slot;
        // Hold off further leaf requests through the registered ACK. A
        // revoked job drops valid and cannot consume an old completion.
        commit_ack <= sec_commit_valid && !commit_ack &&
            ((sec_leaf_valid && sec_leaf_ready && !active_slot_onehot[sec_commit_slot]) ||
             (active_installed && owner_ready && owner_ready_sync[1] && !stop_inhibit));
        if (!sec_commit_valid || sec_commit_ready) active_installed <= 0;
        else if (sec_active_accept) active_installed <= 1;
        if (!sec_revoke_valid) revoke_issued <= 0;
        else if (sec_slot_issue || sec_global_issue) begin
          revoke_issued <= 1;
          revoke_scope_all <= sec_revoke_all;
        end
      end
    end
    assign sec_leaf_valid = sec_commit_valid && counters_ready && !active_installed && !commit_ack && state == IDLE &&
        !schedule_pending && !stop_inhibit && !event_live &&
        (!active_slot_onehot[sec_commit_slot] || (security_frames_ready && owner_ready));
    assign sec_commit_ready = commit_ack && !stop_inhibit;
    assign sec_commit_rx_counter = have_snapshot ? saved_rx_counter : 39'd0;
    assign sec_commit_tx_counter = have_snapshot ? counter_word : 39'd0;
    assign sec_commit_tx_direction = tx_direction[sec_commit_slot];

    wire aes_reset_n, aes_next, aes_ready, aes_result_valid;
    wire [127:0] aes_key, aes_block, aes_result;
    wire entropy_valid, entropy_error, entropy_ready;
    wire [255:0] entropy_word;
    if (SYNTH_RO) begin : hardware_entropy
      (* keep_hierarchy = "yes" *) sle_sec_trng trng (
          .clk(s_axi_aclk),
          .reset_n(s_axi_aresetn),
          .scrub_req(sec_revoke_valid),
          .test_bit_valid(1'b0),
          .test_bit(1'b0),
          .entropy_valid(entropy_valid),
          .entropy_ready(entropy_ready),
          .entropy_word(entropy_word),
          .entropy_fault(entropy_error)
      );
      assign sec_entropy_ready = 0;
    end else begin : external_entropy
      assign entropy_valid = sec_entropy_valid;
      assign entropy_error = sec_entropy_error;
      assign entropy_word = sec_entropy_word;
      assign sec_entropy_ready = entropy_ready;
    end
    // Close background admission as soon as Transport begins processing an
    // EVENT or FRAME. Those paths wait at their admission edge for any
    // AES block that started during idle to drain.
    wire ccm_reserve = bound && (event_live || (!sec_revoke_valid &&
        (state != IDLE || schedule_pending || !crypto_tx_idle)));
    sle_sec_subsystem #(
        .SHARED_GENERATION(1),
        .PAIRED_WRITE(1),
        .START_HANDOFF(1)
    ) subsystem (
        .clk(s_axi_aclk),
        .resetn(s_axi_aresetn),
        .s_axi_awaddr({2'b0, aw}),
        .s_axi_awvalid(sec_write),
        .s_axi_awready(),
        .s_axi_wdata(wd),
        .s_axi_wstrb(strobes),
        .s_axi_wvalid(sec_write),
        .s_axi_wready(),
        .s_axi_bresp(sec_bresp),
        .s_axi_bvalid(sec_bvalid),
        .s_axi_bready(1'b1),
        .s_axi_araddr({2'b0, s_axi_araddr}),
        .s_axi_arvalid(sec_read_address && read_start),
        .s_axi_arready(sec_arready),
        .s_axi_rdata(sec_rdata),
        .s_axi_rresp(sec_rresp),
        .s_axi_rvalid(sec_rvalid),
        .s_axi_rready(sec_reading),
        .command_done(sec_command_done),
        .slot_bound(slot_bound),
        .slot_binding(slot_binding),
        .slot_sk_mode(slot_sk_mode),
        .slot_local_first(tx_direction),
        .slot_revoking(sec_revoking),
        .admission_fence(sec_admission_fence),
        .commit_valid(sec_commit_valid),
        .commit_ready(sec_commit_ready),
        .commit_slot(sec_commit_slot),
        .commit_key(sec_commit_key),
        .commit_iv(sec_commit_iv),
        .commit_handle(sec_commit_handle),
        .commit_binding(sec_commit_binding),
        .stop_req(stop_busy || state == CLEAR_OWNER || (end_session && state == CLEAR_WAIT)),
        .stop_done(sec_stop_done),
        .revoke_valid(sec_revoke_valid),
        .revoke_all(sec_revoke_all),
        .revoke_slot(sec_revoke_slot),
        .drain_done(revoke_current && sec_drained),
        .clear_done(data_cleared),
        .ccm_reserve(ccm_reserve),
        .ccm_aes_clear(ccm_aes_request[257]),
        .ccm_aes_req(ccm_aes_request[256]),
        .ccm_aes_key(ccm_aes_request[255:128]),
        .ccm_aes_block(ccm_aes_request[127:0]),
        .ccm_aes_cleared(ccm_aes_reply[130]),
        .ccm_aes_grant(ccm_aes_reply[129]),
        .ccm_aes_result_valid(ccm_aes_reply[128]),
        .ccm_aes_result(ccm_aes_reply[127:0]),
        .ccm_aes_idle(sec_aes_idle),
        .aes_reset_n(aes_reset_n),
        .aes_next(aes_next),
        .aes_key(aes_key),
        .aes_block(aes_block),
        .aes_ready(aes_ready),
        .aes_result(aes_result),
        .aes_result_valid(aes_result_valid),
        .entropy_valid(entropy_valid),
        .entropy_error(entropy_error),
        .entropy_word(entropy_word),
        .entropy_ready(entropy_ready)
    );
    sle_sec_aes8 core (
        .clk(s_axi_aclk),
        .reset_n(aes_reset_n),
        .next(aes_next),
        .key(aes_key),
        .block(aes_block),
        .ready(aes_ready),
        .result(aes_result),
        .result_valid(aes_result_valid)
    );
  end else begin : legacy_security
    assign {sec_arready, sec_bvalid, sec_rvalid, sec_bresp, sec_rresp,
            sec_rdata, sec_command_done, sec_commit_valid, sec_commit_ready, sec_leaf_valid, sec_commit_slot,
            sec_commit_key, sec_commit_iv, sec_commit_handle, sec_commit_binding, sec_revoking, sec_admission_fence,
            sec_commit_rx_counter, sec_commit_tx_counter, sec_commit_tx_direction,
            sec_revoke_valid, sec_revoke_all, sec_revoke_slot, sec_global_issue, sec_slot_issue,
            sec_entropy_ready, ccm_aes_reply, sec_context_duplicate} = 0;
    assign {sec_aes_idle, sec_initial_ready, sec_stop_done} = 3'b111;
    assign sec_slot_clear_target = 0;
  end

  if (SECURITY_ENABLED) begin : sec_tx_binding
    assign sec_tx_id_src[63:16] = 0;
    (* keep_hierarchy = "yes" *) sle_io_sec_tx #(
        .FRAME_WIDTH(16)
    ) binding (
        .cpu_clk(s_axi_aclk),
        .cpu_resetn(s_axi_aresetn),
        .clear_cpu(clearing || erase_active_cpu || stop_config_clear || quarantined || !bound),
        .request_cpu(state == FRAME_OFFER && !stop_inhibit && sec_aes_idle && secure_offer),
        .frame_cpu(bank_tag[load_bank]),
        .generation_cpu(bank_generation[load_bank]),
        .switch_src(RESIDENT && switch_accepted),
        .candidate_meta(rx_candidate_meta_src[103:38]),
        .restored_meta(rx_candidate_restore_src[103:38]),
        .security_cpu(private_context[720] ? private_context[559:464] : 96'd0),
        .length_cpu(plain_length),
        .ready_cpu(secure_offer_ready),
        .idle_cpu(crypto_tx_idle),
        .done_cpu(secure_offer_done),
        .failed_cpu(secure_offer_failed),
        .sn_cpu(secure_offer_sn),
        .nesn_cpu(secure_offer_nesn),
        .byte_valid_cpu(state == SEAL_SEND),
        .byte_last_cpu(byte_index + 1'b1 == plain_length),
        .byte_cpu(staging_q[byte_index[1:0]*8+:8]),
        .byte_ready_cpu(sec_byte_ready),
        .read_cpu(state == CIPHER_READ && !stop_inhibit && sec_read_ready),
        .read_index_cpu(byte_index),
        .read_ready_cpu(sec_read_ready),
        .read_valid_cpu(sec_read_valid),
        .read_data_cpu(sec_read_data),
        .read_accept_cpu(state == CIPHER_CAPTURE || cancel_tx),
        .source_clk(l_clk),
        .source_resetn(source_resetn),
        .enable_src(rx_lmac_enable_src),
        .reset_src(rx_lmac_reset_src || erase_active_src),
        .destroy_src(rx_lmac_destroy_src),
        .quiesce_src(rx_freeze_src || quar_sync_src[1]),
        .expected_security_src(rx_lmac_security_src[559:464]),
        .current_valid_src(rx_lmac_current_valid_src),
        .current_sn_src(rx_lmac_current_sn_src),
        .lookahead_valid_src(rx_lmac_lookahead_valid_src),
        .lookahead_sn_src(rx_lmac_lookahead_sn_src),
        .expected_nesn_src(rx_lmac_expected_nesn_src),
        .current_id_src(rx_lmac_current_id_src),
        .lookahead_id_src(rx_lmac_lookahead_id_src),
        .job_src(sec_tx_job_src),
        .frame_src(sec_tx_id_src[15:0]),
        .security_src(sec_tx_ref_src),
        .length_src(sec_tx_length_src),
        .job_ready_src(sec_tx_job_ready_src),
        .job_reject_src(sec_tx_job_reject_src),
        .cached_src(sec_tx_cached_src),
        .cache_slot_src(sec_tx_cache_slot_src),
        .byte_valid_src(sec_tx_byte_valid_src),
        .byte_last_src(sec_tx_byte_last_src),
        .byte_src(sec_tx_byte_data_src),
        .byte_ready_src(sec_tx_byte_ready_src),
        .result_src(sec_tx_result_valid_src),
        .result_failed_src(sec_tx_result_failed_src),
        .result_ack_src(sec_tx_result_ack_src),
        .read_src(sec_tx_read_src),
        .read_index_src(sec_tx_read_index_src),
        .read_ready_src(sec_tx_read_ready_src),
        .read_valid_src(sec_tx_read_valid_src),
        .read_data_src(sec_tx_read_data_src),
        .read_accept_src(sec_tx_read_accept_src),
        .access_settled_src(sec_tx_access_settled_src)
    );
  end else begin : no_sec_tx_binding
    assign rx_candidate_meta_src[103:38] = 0;
    assign crypto_tx_idle = 1'b1;
    assign {secure_offer_ready, secure_offer_done, secure_offer_failed, secure_offer_sn,
            secure_offer_nesn, sec_byte_ready, sec_read_ready, sec_read_valid, sec_read_data,
            sec_tx_job_src, sec_tx_id_src, sec_tx_ref_src, sec_tx_length_src, sec_tx_byte_valid_src,
            sec_tx_byte_last_src, sec_tx_byte_data_src, sec_tx_result_ack_src, sec_tx_read_src,
            sec_tx_read_index_src, sec_tx_read_accept_src, sec_tx_access_settled_src} = 0;
  end

endmodule

(* keep_hierarchy = "yes" *) module sle_io_staging_ram (
    input wire clk,
    input wire [3:0] we,
    input wire [9:0] waddr,
    input wire [31:0] wdata,
    input wire [9:0] raddr,
    output reg [31:0] rdata
);
  (* ram_style = "block" *) reg [31:0] mem[0:1023];
  integer i;
  always @(posedge clk) begin
    for (i = 0; i < 4; i = i + 1) if (we[i]) mem[waddr][i*8+:8] <= wdata[i*8+:8];
    rdata <= mem[raddr];
  end
endmodule
