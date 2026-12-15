// SPDX-License-Identifier: AGPL-3.0-only
// CPU register decode is purely combinational. Source decisions use the
// captured command only. All observation and cadence state runs on l_clk.
module sle_pl_io_rx_profile_check #(
    parameter integer MULTIRATE_RX = 0,
    parameter integer MULTIRATE_LINK = 0,
    parameter integer FT1_A2_16 = 0,
    parameter integer FT2_ACTIVE = 0,
    parameter integer HC_IRQ_CAPABLE = 0
) (
    // AXI-local capability and write checks
    input wire ps_busy_cpu,
    input wire rx_fast_permit_cpu,
    input wire [31:0] wdata_cpu,
    input wire [31:0] mb_phy_link_cpu,
    output wire [31:0] capabilities_cpu,
    output wire legal_phy_write,
    output wire mb_ft2_cpu,
    output wire mb_ft1_a2_16_cpu,
    output wire [1:0] mb_ft2_rate_cpu,
    // Source-local PHY_ENABLE and PHY_RECONFIG checks
    input wire [31:0] cmd_phy_arg_src,
    input wire [31:0] cmd_phy_link_src,
    input wire [31:0] cmd_phy_init_src,
    input wire phy_enabled_src,
    input wire reconfig_src,
    input wire cmd_flags_src,
    input wire epoch_matches,
    input wire source_anchored,
    input wire rx_context_drained_source,
    input wire snapshot_scrub,
    input wire source_destroy,
    output wire bad_phy_request_src,
    output wire [3:0] cmd_phy_mode_src,
    output wire [1:0] cmd_ft2_rate_src,
    // Fixed-profile sample admission and diagnostics
    input wire l_clk,
    input wire source_resetn,
    input wire raw_adc_reset,
    input wire fir_active,
    input wire valid_i,
    input wire valid_q,
    input wire [3:0] actual_enable_mask,
    input wire waiting_anchor,
    input wire aligned_src,
    input wire pack_hold_src,
    input wire flush_req_src,
    input wire source_epoch_valid,
    input wire source_fault,
    input wire clock_fault_src,
    input wire source_anchor_load,
    input wire [63:0] observation_pairs_src,
    output reg [63:0] observation_pairs_next,
    output reg [63:0] observation_clocks_src,
    output reg [63:0] source_now_src,
    output reg [5:0] observation_flags_src,
    output reg [5:0] anchor_age_src,
    output reg pair_valid_src,
    output reg observation_full_src,
    output reg cadence_fault_src,
    output reg anchor_timeout_src,
    output wire observation_pair,
    output wire profile_ok,
    output wire profile_live,
    output wire alignment_ok,
    output wire input_error,
    output wire health_fault_src,
    output wire sample_valid,
    output wire epoch_load_src
);
  localparam MULTIRATE = MULTIRATE_LINK || MULTIRATE_RX;
  localparam PHY_RECONFIG_CAPABLE = FT2_ACTIVE || FT1_A2_16;

  function [1:0] ft2_rate(input [1:0] select_rate);
    case (select_rate)
      1: ft2_rate = 0;  // 1 Msym/s
      2: ft2_rate = 2;  // 4 Msym/s
      default: ft2_rate = 1;  // legacy 2 Msym/s
    endcase
  endfunction
  function ft2_link_config(input [31:0] link);
    ft2_link_config = FT2_ACTIVE && link[29:28] == 3 && link[25:24] == 1 && link[31:30] != 3;
  endfunction
  function ft1_a2_16_config(input [31:0] link);
    ft1_a2_16_config = FT1_A2_16 && link[31:24] == 8'h2d;
  endfunction

  // Decode each domain's copy locally. No source status feeds AXI decode.
  assign mb_ft2_cpu = ft2_link_config(mb_phy_link_cpu);
  assign mb_ft1_a2_16_cpu = ft1_a2_16_config(mb_phy_link_cpu);
  assign mb_ft2_rate_cpu = ft2_rate(mb_phy_link_cpu[31:30]);
  wire gfsk_rate_write = wdata_cpu[27:26] == 1 || wdata_cpu[27:26] == 2;
  assign legal_phy_write = ft1_a2_16_config(
      wdata_cpu
  ) || ft2_link_config(
      wdata_cpu
  ) || wdata_cpu[31:26] == 0 ||
      (MULTIRATE_LINK && (wdata_cpu[31:24] == 8'h0c ||
                          (wdata_cpu[31:28] == 4'h2 && gfsk_rate_write && wdata_cpu[24]))) ||
      (MULTIRATE_RX && wdata_cpu[31:28] == 0 && gfsk_rate_write);
  assign capabilities_cpu = {
    15'd0,
    HC_IRQ_CAPABLE[0],
    FT1_A2_16[0],
    FT2_ACTIVE[0],  // A2 RX without data pilots
    FT2_ACTIVE[0],  // A2 per-frame MCS8 receive
    PHY_RECONFIG_CAPABLE[0],
    FT2_ACTIVE[0],
    FT2_ACTIVE[0],
    1'b0,
    FT2_ACTIVE[0],
    1'b0,
    (MULTIRATE_LINK != 0),
    (MULTIRATE_LINK != 0),
    (MULTIRATE && rx_fast_permit_cpu),
    MULTIRATE[0],
    2'b11,  // No vendor TX DMA or raw capture
    ps_busy_cpu
  };

  wire cmd_ft2_src = ft2_link_config(cmd_phy_link_src);
  assign cmd_phy_mode_src = {
    MULTIRATE_LINK && cmd_phy_link_src[29], MULTIRATE ? cmd_phy_link_src[28:26] : 3'd0
  };
  wire reconfig_mode_src = cmd_phy_mode_src == 0 || cmd_phy_mode_src == 3 ||
                           cmd_phy_mode_src == 9 || cmd_phy_mode_src == 10 ||
                           ft1_a2_16_config(
      cmd_phy_link_src
  ) || (cmd_ft2_src && !cmd_phy_link_src[27]);
  assign cmd_ft2_rate_src = ft2_rate(cmd_phy_link_src[31:30]);
  wire bad_mode = reconfig_src ? (!phy_enabled_src || !reconfig_mode_src) : phy_enabled_src;
  wire bad_args = |cmd_phy_arg_src[31:8] || (cmd_phy_arg_src[7] && !cmd_ft2_src);
  wire reserved_bits = !cmd_ft2_src && (MULTIRATE_LINK ? |cmd_phy_link_src[31:30] :
                      MULTIRATE_RX ? |cmd_phy_link_src[31:29] : |cmd_phy_link_src[31:26]);
  wire busy_context = (reconfig_src || (MULTIRATE && |cmd_phy_link_src[28:26])) &&
                      (!rx_context_drained_source || snapshot_scrub || source_destroy);
  // Same context contract as sle_phy_frame_rx cfg_load.
  wire bad_context = cmd_phy_link_src[24] ? cmd_phy_link_src[23:0] == 24'hffffff :
                    (cmd_phy_link_src[23:0] != 24'hffffff || cmd_phy_link_src[25] ||
                     cmd_phy_init_src != 32'h00555555);
  assign bad_phy_request_src = bad_mode || !source_epoch_valid || !source_anchored ||
       !aligned_src || pack_hold_src || !cmd_flags_src || !epoch_matches ||
       bad_args || reserved_bits || busy_context || bad_context;

  assign profile_ok = (actual_enable_mask == 4'b0011) && !fir_active;
  reg profile_sampled;
  always @(posedge l_clk) profile_sampled <= source_resetn && profile_ok;
  // Qualify a newly supported profile for one clock. The raw check still
  // closes admission immediately on profile loss and timestamps stay aligned.
  assign profile_live = profile_sampled && profile_ok;
  assign alignment_ok = aligned_src && !raw_adc_reset;
  assign observation_pair = !raw_adc_reset && profile_ok && valid_i && valid_q;
  wire identity_exhausted = (source_epoch_valid || waiting_anchor) &&
        observation_pair && observation_full_src;
  // Fixed supported profile: a legal pair on every second l_clk edge.
  // Age zero is the first edge AFTER the anchor/previous legal pair.
  reg cadence_phase_src;
  reg anchor_age_max_src;
  wire cadence_monitor = source_epoch_valid && !pack_hold_src && !flush_req_src;
  wire cadence_violation = cadence_monitor && (observation_pair ^ cadence_phase_src);
  wire anchor_violation = waiting_anchor && !observation_pair && anchor_age_max_src;
  assign health_fault_src = clock_fault_src || cadence_fault_src || anchor_timeout_src ||
        cadence_violation || anchor_violation;
  assign input_error = (valid_i ^ valid_q) || identity_exhausted || health_fault_src;
  assign epoch_load_src = waiting_anchor && profile_live && observation_pair && !input_error;
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      cadence_phase_src <= 0;
      anchor_age_src <= 0;
      anchor_age_max_src <= 0;
      cadence_fault_src <= 0;
      anchor_timeout_src <= 0;
    end else begin
      if (!waiting_anchor || observation_pair) begin
        anchor_age_src <= 0;
        anchor_age_max_src <= 0;
      end else if (anchor_age_src != 63) begin
        anchor_age_src <= anchor_age_src + 1'b1;
        if (anchor_age_src == 62) anchor_age_max_src <= 1'b1;
      end
      if (anchor_violation) anchor_timeout_src <= 1;
      if (epoch_load_src || !cadence_monitor) cadence_phase_src <= 0;
      else cadence_phase_src <= ~cadence_phase_src;
      if (cadence_violation) cadence_fault_src <= 1;
    end
  end
  assign sample_valid = source_epoch_valid && !pack_hold_src && !source_fault && profile_live &&
                      alignment_ok && !input_error && valid_i && valid_q;

  // The passive counters survive INIT/STOP/FLUSH. The mailbox samples them
  // before the DONE-edge increment. The absolute pair register stays at the
  // epoch observer boundary in the parent.
  always @* begin
    observation_pairs_next = observation_pairs_src;
    if (!source_resetn) observation_pairs_next = 0;
    else if (observation_pair && !observation_full_src)
      observation_pairs_next = observation_pairs_src + 1'b1;
  end
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      observation_full_src <= 0;
      observation_clocks_src <= 0;
      observation_flags_src <= 0;
      source_now_src <= 0;
    end else begin
      // The anchor uses the pre-edge count. Add the current increment to
      // zero on reload to keep a 64-bit subtract off the reply path.
      source_now_src <= (source_anchor_load ? 64'd0 : source_now_src) +
                (observation_pair && !observation_full_src);
      if (&observation_clocks_src) observation_flags_src[5] <= 1;
      else observation_clocks_src <= observation_clocks_src + 1'b1;
      if (observation_pair) begin
        observation_flags_src[0] <= 1;
        if (observation_full_src) observation_flags_src[4] <= 1;
        else begin
          // On a nonsaturated increment, only MAX-1 has all upper bits set.
          observation_full_src <= &observation_pairs_src[63:1];
        end
      end
      if (!raw_adc_reset && profile_ok && (valid_i ^ valid_q)) observation_flags_src[1] <= 1;
      if (observation_flags_src[0] && raw_adc_reset) observation_flags_src[2] <= 1;
      if (observation_flags_src[0] && !profile_ok) observation_flags_src[3] <= 1;
    end
  end

  // Preserve the two-sample observation phase and registered count update.
  reg half_valid_src;
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      half_valid_src <= 0;
      pair_valid_src <= 0;
    end else begin
      pair_valid_src <= 0;
      if (pack_hold_src || source_fault || !profile_ok || !alignment_ok || input_error ||
          flush_req_src || (!source_epoch_valid && !epoch_load_src))
        half_valid_src <= 0;
      else if (epoch_load_src) begin
        // The INIT anchor is sample zero.
        half_valid_src <= 1;
      end else if (sample_valid) begin
        pair_valid_src <= half_valid_src;
        half_valid_src <= !half_valid_src;
      end
    end
  end
endmodule
