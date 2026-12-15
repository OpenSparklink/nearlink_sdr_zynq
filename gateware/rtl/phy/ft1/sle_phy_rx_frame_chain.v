// SPDX-License-Identifier: AGPL-3.0-only
// Centre-frequency GFSK A1/A2 receiver. Native IQ tags count ADC samples.
// No ADC CDC, NCO/FIR, production DMA or RF-time mapping.
module sle_phy_rx_frame_chain #(
    parameter integer IQ_SMOOTH = 0,
    parameter integer REPLY_ADMISSION = 0,
    parameter integer RX_RESERVATIONS = 0,
    parameter integer PAYLOAD_READ_CLOCK = 0,
    parameter integer FRAME_LEASE = 0,
    parameter GROUP_AGGREGATE = 0,
    parameter MULTIRATE = 0
) (
    input wire clk,
    input wire rd_clk,
    input wire payload_rd_en,
    input wire [1:0] payload_rd_phase,
    input wire [3:0] payload_hold,
    input wire admission,
    output wire groups_drained,
    input wire rst,
    input wire cancel,
    input wire cfg_load,
    // 0: 1M @ 4 MS/s, 1: 2M @ 16 MS/s, 2: 4M @ 16 MS/s.
    input wire [1:0] cfg_rate,
    input wire cfg_factory,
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
    input wire signed [15:0] s_i,
    input wire signed [15:0] s_q,
    input wire [63:0] s_sample,
    output wire frame_valid,
    input wire frame_ready,
    output wire frame_connect,
    output wire frame_crc32,
    output wire [10:0] frame_length,
    output wire [19:0] frame_info,
    output wire [63:0] frame_sample,
    output wire [63:0] frame_segment,
    output wire [1:0] frame_phase,
    input wire [10:0] rd_addr,
    output wire [7:0] rd_data,
    output reg [31:0] duplicates,
    output wire [31:0] crc12_fail_count,
    output wire [31:0] crc24_fail_count,
    output wire [31:0] crc32_fail_count,
    output wire [31:0] unsupported_count,
    output wire [31:0] overflow_count,
    output wire [31:0] gap_count,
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
    output wire [23:0] agg_body_sync_low,
    output wire [23:0] agg_terminal_low
);
  wire configured = cfg_valid;
  wire control = rst || cancel || cfg_load;
  wire iq_ready, bit_valid, bit_ready, bit_value, bit_discontinuity;
  wire [63:0] bit_sample;
  wire candidate_valid, candidate_ready;
  wire decoder_drained;
  assign groups_drained = decoder_drained;
  // Use four phase slots per symbol for duplicate comparison. At 2M the
  // four parsers consume the even-numbered raw samples of each 8-sample
  // symbol. Descriptor, deadline and event timestamps retain native units.
  wire eight_sps, access16;
  // The legacy discriminator sees consecutive 4 MS/s ordinals. The parser
  // translates its decisions back to the physical sample domain at each lane.
  wire [63:0] front_sample = access16 ? {2'b0, s_sample[63:2]} : s_sample;
  wire [63:0] phase_tag = access16 ? {2'b0, frame_sample[63:2]} : eight_sps ? {1'b0, frame_sample[63:1]} : frame_sample;
  reg have_last;
  reg [63:0] last_segment;
  // [sample-4, sample+4] spans two adjacent groups of eight. Both ends
  // have the same low three bits. Keep the extra bit to exclude a group
  // outside the unsigned 64-bit sample space at either end.
  wire [64:0] lower_bound = {1'b0, phase_tag} - 65'd4;
  wire [64:0] upper_bound = {1'b0, phase_tag} + 65'd4;
  reg [61:0] lower_group, upper_group;
  reg [2:0] boundary_low;
  wire [61:0] candidate_group = {1'b0, phase_tag[63:3]};
  wire same_window = (candidate_group == lower_group && phase_tag[2:0] >= boundary_low) ||
                     (candidate_group == upper_group && phase_tag[2:0] <= boundary_low);
  reg [31:0] last_sample32;
  wire signed [31:0] sample_delta = phase_tag[31:0] - last_sample32;
  wire duplicate = have_last && frame_segment == last_segment &&
                   (GROUP_AGGREGATE ? sample_delta >= -32'sd4 && sample_delta <= 32'sd4 : same_window);
  assign s_ready = configured && !control && iq_ready;
  assign frame_valid = candidate_valid && !duplicate && !control;
  assign candidate_ready = !control && (duplicate || frame_ready);

  sle_phy_fm_discriminator #(
      .IQ_SMOOTH(IQ_SMOOTH)
  ) front (
      .clk(clk),
      .rst(rst),
      .cancel(cancel || cfg_load),
      .s_valid(s_valid && configured && !control && (!access16 || s_sample[1:0] == 0)),
      .s_ready(iq_ready),
      .s_i(s_i),
      .s_q(s_q),
      .s_sample(front_sample),
      .m_valid(bit_valid),
      .m_ready(bit_ready),
      .m_bit(bit_value),
      .m_sample(bit_sample),
      .m_discontinuity(bit_discontinuity),
      .discontinuities(),
      .primed()
  );
  sle_phy_frame_rx #(
      .MULTIRATE(MULTIRATE),
      .REPLY_ADMISSION(REPLY_ADMISSION),
      .RX_RESERVATIONS(RX_RESERVATIONS),
      .PAYLOAD_READ_CLOCK(PAYLOAD_READ_CLOCK),
      .GROUP_AGGREGATE(GROUP_AGGREGATE),
      .FRAME_LEASE(FRAME_LEASE)
  ) decoder (
      .clk(clk),
      .rd_clk(rd_clk),
      .payload_rd_en(payload_rd_en),
      .payload_rd_phase(payload_rd_phase),
      .payload_hold(payload_hold),
      .admission(admission),
      .groups_drained(decoder_drained),
      .rst(rst),
      .cancel(cancel),
      .cfg_load(cfg_load),
      .cfg_rate(cfg_rate),
      .cfg_factory(cfg_factory),
      .eight_sps(eight_sps),
      .access16(access16),
      .cfg_seed(cfg_seed),
      .cfg_connect(cfg_connect),
      .cfg_lid(cfg_lid),
      .cfg_crc32(cfg_crc32),
      .cfg_crc_init(cfg_crc_init),
      .cfg_busy(cfg_busy),
      .cfg_valid(cfg_valid),
      .cfg_reject(cfg_reject),
      .cfg_error(cfg_error),
      .cfg_reject_count(cfg_reject_count),
      .s_valid(bit_valid),
      .s_ready(bit_ready),
      .s_bit(bit_value),
      .s_sample(bit_sample),
      .s_discontinuity(bit_discontinuity),
      .factory_carrier_onset(1'b0),
      .source_now(s_sample),
      .soft_sync(1'b0),
      .soft_sync_sample(64'd0),
      .cfg_sync_word(),
      .candidate_held(),
      .symbol_stop(),
      .frame_valid(candidate_valid),
      .frame_ready(candidate_ready),
      .frame_length(frame_length),
      .frame_info(frame_info),
      .frame_connect(frame_connect),
      .frame_crc32(frame_crc32),
      .frame_sample(frame_sample),
      .frame_segment(frame_segment),
      .frame_phase(frame_phase),
      .rd_addr(rd_addr),
      .rd_data(rd_data),
      .crc12_fail_count(crc12_fail_count),
      .crc24_fail_count(crc24_fail_count),
      .crc32_fail_count(crc32_fail_count),
      .unsupported_count(unsupported_count),
      .overflow_count(overflow_count),
      .gap_count(gap_count),
      .ev_header_ok(ev_header_ok),
      .ev_body_ok(ev_body_ok),
      .ev_body_fail(ev_body_fail),
      .ev_truncated(ev_truncated),
      .ev_info(ev_info),
      .ev_sync(ev_sync),
      .ev_segment(ev_segment),
      .ev_last(ev_last),
      .ev_progress(ev_progress),
      .ev_terminal(ev_terminal),
      .tap_payload(tap_payload),
      .tap_crc(tap_crc),
      .tap_plain(tap_plain),
      .tap_byte_valid(tap_byte_valid),
      .tap_byte_data(tap_byte_data),
      .tap_byte_index(tap_byte_index),
      .transport_publish_valid(transport_publish_valid),
      .transport_publish_allow(transport_publish_allow),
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
      .agg_terminal_low(agg_terminal_low),
      .reply_publish_valid(reply_publish_valid),
      .reply_publish_allow(reply_publish_allow)
  );
  always @(posedge clk) begin
    if (control) begin
      have_last <= 0;
      lower_group <= 0;
      upper_group <= 0;
      boundary_low <= 0;
      last_segment <= 0;
      duplicates <= 0;
    end else if (candidate_valid && candidate_ready) begin
      if (duplicate) begin
        if (duplicates != 32'hffffffff) duplicates <= duplicates + 1'b1;
      end else begin
        have_last <= 1;
        lower_group <= lower_bound[64:3];
        upper_group <= upper_bound[64:3];
        boundary_low <= lower_bound[2:0];
        last_segment <= frame_segment;
        if (GROUP_AGGREGATE) last_sample32 <= phase_tag[31:0];
      end
    end
  end
endmodule
