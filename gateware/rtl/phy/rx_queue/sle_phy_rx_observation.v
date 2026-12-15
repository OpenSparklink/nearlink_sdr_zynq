// SPDX-License-Identifier: AGPL-3.0-only
// Reservation credits, terminal observations and both frame metadata banks.
// Retained metadata is forwarded on acceptance and committed one edge later.
// Unreserved queues write the selected bank directly on producer admission.
module sle_phy_rx_observation #(
    parameter integer RETAIN_SLOTS = 0,
    parameter integer RX_RESERVATIONS = 0,
    parameter integer SECURITY = 0
) (
    input wire clk,
    input wire queue_rst,
    input wire reserve_window,
    input wire [1:0] held,
    input wire [1:0] exhausted,
    input wire reserve_request,
    input wire [3:0] reserve_token,
    input wire [1:0] reserve_mask,
    output reg reserve_ready,
    output reg reserve_done,
    output reg [3:0] credit_token,
    output reg [1:0] credit_mask,
    output reg [1:0] reservation_ok,
    input wire [1:0] observation_retire,
    input wire [3:0] observation_token,

    input wire observation_self,
    input wire ingest_slot,
    input wire accept_frame,
    input wire accept_failure,
    input wire cut_failure,
    input wire failure_owned,
    input wire stop_frame,
    input wire mode_denied,
    input wire drop_frame,
    input wire discard_failure,
    input wire push,
    input wire tail,
    input wire unpublished,
    input wire lmac_commit,
    input wire lmac_header_failure,
    input wire mic_failed,
    input wire stopped,
    input wire expired,

    input wire strip_mic,
    input wire s_connect,
    input wire s_crc32,
    input wire [10:0] s_length,
    input wire [19:0] s_info,
    input wire [63:0] s_sample,
    input wire [63:0] s_segment,
    input wire [1:0] s_phase,
    input wire [23:0] s_last_low,
    input wire failure_crc,
    input wire [63:0] failure_anchor,
    input wire [23:0] failure_terminal_low,
    input wire [19:0] failure_info,
    output reg [15:0] capacity_drops,
    output reg [1:0] observation_valid,
    output wire [10:0] observation_length0,
    observation_length1,
    output wire [127:0] observation0,
    output wire [127:0] observation1,
    input wire read_slot,
    output wire [162:0] queue_read_metadata,
    input wire reclaim_slot,
    output wire reclaim_nonempty
);
  reg connect_mem[0:1], crc32_mem[0:1];
  reg [10:0] length_mem[0:1];
  reg [19:0] info_mem  [0:1];
  reg [63:0] sample_mem[0:1], segment_mem[0:1];
  reg [1:0] phase_mem[0:1];
  wire retained_path = RX_RESERVATIONS && RETAIN_SLOTS;
  reg [118:0] metadata_data;
  reg [67:0] frame_metadata_data;
  reg [1:0] metadata_pending;
  reg frame_metadata_pending;
  wire [118:0] metadata_view[0:1];
  wire [10:0] metadata_length[0:1];
  reg [23:0] last_low_mem[0:1];
  integer metadata_bank;
  reg [1:0] observation_frame, observation_crc_failed, observation_stopped;
  reg [1:0] observation_duplicate, observation_lmac_failed, observation_mode_denied;
  reg [1:0] observation_expired, observation_header_only, observation_mic_failed;

  wire [67:0] frame_metadata_view = retained_path && metadata_pending[read_slot] &&
      frame_metadata_pending ? frame_metadata_data :
      {connect_mem[read_slot], crc32_mem[read_slot], segment_mem[read_slot], phase_mem[read_slot]};
  assign queue_read_metadata = {
    frame_metadata_view[67:66], metadata_view[read_slot][118:24], frame_metadata_view[65:0]
  };
  assign reclaim_nonempty = metadata_length[reclaim_slot] != 0;

  genvar fact;
  wire [127:0] observations[0:1];
  generate
    for (fact = 0; fact < 2; fact = fact + 1) begin : observation_view
      // Forward the accepted metadata while the registered write is pending.
      // Failure facts can be visible to the observer on the acceptance edge.
      assign metadata_view[fact] = retained_path && metadata_pending[fact] ? metadata_data :
          {length_mem[fact], info_mem[fact], sample_mem[fact], last_low_mem[fact]};
      assign metadata_length[fact] = metadata_view[fact][118:108];
      assign observations[fact] = {
        observation_frame[fact],
        (observation_frame[fact] || observation_duplicate[fact] ||
                 observation_header_only[fact]) ? 3'd0 : 3'd5,
        (observation_frame[fact] || observation_header_only[fact]) ? 8'd0 : observation_stopped[fact] ? 8'd21 :
                    observation_expired[fact] ? 8'd9 : observation_mode_denied[fact] ? 8'd26 :
                    observation_mic_failed[fact] ? 8'd13 :
                    (observation_duplicate[fact] || observation_lmac_failed[fact]) ? 8'd14 :
                    (observation_crc_failed[fact] ? 8'd11 : 8'd12),
        (observation_frame[fact] || observation_duplicate[fact] || observation_header_only[fact] ||
                 observation_lmac_failed[fact] || observation_mode_denied[fact] || observation_mic_failed[fact]) ?
                    (metadata_length[fact] == 0 ? 8'h02 : 8'h22) :
                    (observation_crc_failed[fact] && !observation_stopped[fact] ? 8'h32 : 8'h42),
        metadata_view[fact][107:88],
        metadata_view[fact][23:0],
        metadata_view[fact][87:24]
      };
    end
  endgenerate
  assign observation_length0 = retained_path ? metadata_length[0] : 11'd0;
  assign observation_length1 = retained_path ? metadata_length[1] : 11'd0;
  assign observation0 = retained_path ? observations[0] : 128'd0;
  assign observation1 = retained_path ? observations[1] : 128'd0;

  // Acceptance and owner state still advance on the original edge. Only
  // the metadata bank write follows a clock later, from local registers.
  always @(posedge clk) begin
    metadata_pending <= !queue_rst && retained_path &&
        (accept_frame || accept_failure || stop_frame || mode_denied) ? (2'b01 << ingest_slot) : 0;
    // Observer-only facts leave the existing frame snapshot fields alone.
    frame_metadata_pending <= accept_frame;
    frame_metadata_data <= {s_connect, s_crc32, s_segment, s_phase};
    metadata_data <= {
      accept_failure || stop_frame ? 11'd0 : (strip_mic ? s_length - 11'd4 : s_length),
      accept_failure ? {failure_info, failure_anchor, failure_terminal_low} :
          {s_info, s_sample, s_last_low}
    };
  end

  always @(posedge clk) begin
    if (!queue_rst) begin
      for (metadata_bank = 0; metadata_bank < 2; metadata_bank = metadata_bank + 1) begin
        if (retained_path && metadata_pending[metadata_bank]) begin
          {length_mem[metadata_bank], info_mem[metadata_bank], sample_mem[metadata_bank],
               last_low_mem[metadata_bank]} <= metadata_data;
          if (frame_metadata_pending)
            {connect_mem[metadata_bank], crc32_mem[metadata_bank],
                 segment_mem[metadata_bank], phase_mem[metadata_bank]} <= frame_metadata_data;
        end
      end
      if (!retained_path && accept_frame) begin
        {connect_mem[ingest_slot], crc32_mem[ingest_slot], segment_mem[ingest_slot],
         phase_mem[ingest_slot]} <= {
          s_connect, s_crc32, s_segment, s_phase
        };
        {length_mem[ingest_slot], info_mem[ingest_slot], sample_mem[ingest_slot]} <= {
          s_length, s_info, s_sample
        };
      end
    end
  end

  // The admission verdict arrives late. Compute both saturated increments
  // from the counter alone, then select after the verdict; do not append
  // a carry chain to the RX selection/LMAC/discard combinational path.
  wire [15:0] drops_one = (&capacity_drops) ? 16'hffff : capacity_drops + 16'd1;
  wire [15:0] drops_two = (&capacity_drops[15:1]) ? 16'hffff : capacity_drops + 16'd2;

  // One short compare, one source-registered permission per class. Install
  // context and wait two edges before opening RX/ARM; late grants cannot
  // retroactively change the permission latched by the reply executor.
  always @(posedge clk) begin
    if (queue_rst || !retained_path) reservation_ok <= 0;
    else begin
      reservation_ok <= {2{observation_token == credit_token}} & credit_mask & ~observation_retire;
      if (reserve_request && reserve_ready) reservation_ok <= 0;
      if (accept_frame || stop_frame || mode_denied) reservation_ok[observation_self] <= 0;
      if (accept_failure) reservation_ok[0] <= 0;
    end
  end

  // The legacy FIFO has no reservations. Its metadata writes above still
  // run while these independent observation outputs stay at zero.
  always @(posedge clk) begin
    if (queue_rst || !RETAIN_SLOTS) begin
      reserve_ready <= retained_path && !SECURITY;
      reserve_done <= 0;
      credit_token <= 0;
      credit_mask <= 0;
      capacity_drops <= 0;
      observation_valid <= 0;
      observation_frame <= 0;
      observation_crc_failed <= 0;
      observation_stopped <= 0;
      observation_duplicate <= 0;
      observation_lmac_failed <= 0;
      observation_mode_denied <= 0;
      observation_expired <= 0;
      observation_mic_failed <= 0;
      observation_header_only <= 0;
    end else begin
      reserve_done <= 0;
      if (retained_path) begin
        // Independent terminal and sealed groups can coincide.
        // Count both; parser sync-overflow is a different counter.
        case ({
          drop_frame, discard_failure
        })
          2'b01, 2'b10: capacity_drops <= drops_one;
          2'b11: capacity_drops <= drops_two;
          default: begin
          end
        endcase
        reserve_ready <= reserve_window && !(|credit_mask) && !(|held) && !(|observation_valid);
        if (reserve_request && reserve_ready) begin
          reserve_done  <= 1;
          reserve_ready <= 0;
          credit_token  <= reserve_token;
          credit_mask   <= reserve_mask & ~exhausted;
        end
        if (|observation_retire) begin
          credit_mask <= credit_mask & ~observation_retire;
          observation_valid <= observation_valid & ~observation_retire;
          observation_duplicate <= observation_duplicate & ~observation_retire;
          observation_lmac_failed <= observation_lmac_failed & ~observation_retire;
          observation_mode_denied <= observation_mode_denied & ~observation_retire;
          observation_expired <= observation_expired & ~observation_retire;
          observation_header_only <= observation_header_only & ~observation_retire;
          observation_mic_failed <= observation_mic_failed & ~observation_retire;
        end
        if (accept_failure) begin
          credit_mask[0] <= 0;
          observation_valid[0] <= !failure_owned;
          observation_frame[0] <= 0;
          observation_crc_failed[0] <= failure_crc;
          observation_stopped[0] <= cut_failure;
        end
        if (mode_denied) begin
          credit_mask[0] <= 0;
          observation_valid[0] <= 1;
          observation_frame[0] <= 0;
          observation_mode_denied[0] <= 1;
          observation_stopped[0] <= 0;
        end
        if (unpublished) begin
          observation_valid[0] <= 1;
          observation_frame[0] <= 0;
          observation_duplicate[0] <= lmac_commit && !lmac_header_failure && metadata_length[0] != 0;
          observation_header_only[0] <= lmac_commit && !lmac_header_failure && metadata_length[0] == 0;
          observation_lmac_failed[0] <= !lmac_commit && !lmac_header_failure;
          observation_mic_failed[0] <= mic_failed;
          observation_stopped[0] <= stopped;
          observation_expired[0] <= expired;
        end
        if (stop_frame) begin
          credit_mask[observation_self] <= 0;
          observation_valid[observation_self] <= 1;
          observation_frame[observation_self] <= 0;
          observation_crc_failed[observation_self] <= 0;
          observation_stopped[observation_self] <= 1;
        end
        if (push) begin
          observation_valid[tail]   <= 1;
          observation_frame[tail]   <= 1;
          observation_stopped[tail] <= 0;
        end
        if (accept_frame) credit_mask[observation_self] <= 0;
      end
    end
  end
endmodule
