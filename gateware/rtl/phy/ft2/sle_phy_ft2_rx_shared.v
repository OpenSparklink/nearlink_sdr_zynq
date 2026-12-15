// SPDX-License-Identifier: AGPL-3.0-only
// FT2 A2 connection receiver, one demodulator, LLR FIFO and SC decoder.
// Keep sync stable while enabled; replace event context only between packets.
// A discontinuity must cancel the candidate. All pulses are synchronous.
// Header/wire outputs are tentative; commit a protected PDU only after a
// separate security owner has checked the MIC and the connection state.
module sle_phy_ft2_rx_shared (
    input wire clk,
    rst,
    enable,
    cancel,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [63:0] s_sample,
    input wire [1:0] rate,
    input wire a2_mode,
    pilot4,
    no_data_pilot,
    input wire [63:0] cfg_sync_word,
    input wire [5:0] cfg_slot,
    input wire [23:0] cfg_crc_init,
    output wire candidate_busy,
    output reg candidate_start,
    candidate_abort,
    header_valid,
    output reg [19:0] header_info,
    output reg [7:0] header_lqi,
    output reg wire_valid,
    output reg [7:0] wire_data,
    wire_index,
    output reg air_end_valid,
    frame_done,
    crc24_present,
    crc24_ok,
    output reg [63:0] a2_sync_sample,
    a2_last_sample,
    output reg [23:0] crc24_remainder,
    input wire frame_pop,
    input wire [7:0] rd_addr,
    output wire [7:0] rd_data,
    output reg frame_valid,
    frame_a2,
    output reg [35:0] frame_header,
    output reg [63:0] frame_sync_sample,
    frame_last_sample,
    output wire [31:0] header_errors,
    data_errors,
    dropped_frames
);
  assign header_errors = 0;
  assign data_errors = 0;
  assign dropped_frames = 0;
  wire frame_start, soft_valid, soft_payload, soft_last;
  wire signed [7:0] soft_bit;
  wire [63:0] sync_sample, last_sample;
  reg [63:0] control_last_sample_q;
  wire stop = cancel || !enable || !a2_mode;
  reg active, body, body_complete;
  assign candidate_busy = a2_mode && (active || frame_start);
  reg [10:0] last_data_pos;
  wire reject_header, empty_end, overflow;

  wire decimate, midpoint, overrun, rate_valid;
  wire signed [15:0] input_i, input_q;
  wire [63:0] input_tag;
  sle_phy_ft2_rate_norm normalize (
      .clk(clk),
      .clear(rst || stop),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .s_sample(s_sample),
      .rate(rate),
      .decimate(decimate),
      .midpoint(midpoint),
      .overrun(overrun),
      .rate_valid(rate_valid),
      .input_i(input_i),
      .input_q(input_q),
      .input_tag(input_tag)
  );

  // Decimation leaves two raw ADC phases for each 8-SPS decision. Measure
  // the square-law eye opening on the original 16-SPS signal; a full sync
  // spans 32 symbols. Retain the best neighbouring raw phase for each pair.
  wire [63:0] observed_center = frame_start ? sync_sample : last_sample;
  wire signed [1:0] raw_phase_adjust;
  sle_phy_ft2_eye_phase eye (
      .clk(clk),
      .clear(rst || stop || !decimate),
      .valid(s_valid && decimate),
      .i_sample(s_i),
      .q_sample(s_q),
      .phase(s_sample[3:0]),
      .center_phase(observed_center[3:1]),
      .adjust(raw_phase_adjust)
  );
  wire [63:0] refined_center = decimate ?
      observed_center + {{62{raw_phase_adjust[1]}},raw_phase_adjust} : observed_center;
  sle_phy_ft2_symbol_rx front (
      .clk(clk),
      .rst(rst),
      .enable(enable && a2_mode),
      .cancel(cancel || reject_header || overflow || empty_end || overrun),
      .s_valid(rate_valid),
      .s_i(input_i),
      .s_q(input_q),
      .s_sample(input_tag),
      .rate(rate),
      .half_sample(midpoint),
      .sync_word(cfg_sync_word),
      .pilot4(pilot4),
      .no_data_pilot(no_data_pilot),
      .last_data_pos(last_data_pos),
      .active(),
      .frame_start(frame_start),
      .sync_sample(sync_sample),
      .last_sample(last_sample),
      .llr_valid(soft_valid),
      .llr_payload(soft_payload),
      .llr_first(),
      .llr_last(soft_last),
      .llr(soft_bit)
  );

  reg [27:0] header_bits;
  reg [11:0] bit_count, bits_left;
  reg [11:0] header_crc;
  reg [ 6:0] byte_shift;
  reg block_start, schedule_block, final_block;
  reg [ 3:0] log_n;
  reg [10:0] k;
  wire core_ready, polar_valid, polar_bit, polar_done;
  wire uncoded_header = header_bits[3:0] == 8;
  wire uncoded_body = body && uncoded_header;
  wire signed [7:0] fifo_q;
  wire fifo_q_valid;
  // Header decoding can finish after body LLRs arrive. Consume those bits
  // from the same dewhitened FIFO for the uncoded QPSK payload.
  wire info_valid = uncoded_body ? fifo_q_valid : polar_valid;
  wire info_bit = uncoded_body ? fifo_q[7] : polar_bit;
  wire [11:0] next_header_crc = {header_crc[10:0],1'b0}
                              ^ ({12{header_crc[11] ^ info_bit}} & 12'h80f);
  wire [23:0] next_data_crc = {crc24_remainder[22:0],1'b0}
                            ^ ({24{crc24_remainder[23] ^ info_bit}} & 24'h65b);
  wire [7:0] connection_length = header_bits[24:17];
  wire [11:0] wire_bits = {1'b0, connection_length, 3'b0};
  wire [11:0] uncoded_bits = wire_bits + 12'd24;
  wire core_done = uncoded_body ? fifo_q_valid && bit_count == uncoded_bits - 1'b1 : polar_done;
  wire connection_header = (header_bits[3:0] == 6 || uncoded_header) && header_bits[16:15] == 0 &&
                           header_bits[27:25] == 0 && header_bits[10] == (connection_length == 0);
  wire header_end = active && !body && core_done;
  assign reject_header = header_end && (!connection_header || next_header_crc != 0);
  assign empty_end = header_end && !reject_header && connection_length == 0;
  wire finish_candidate = active && body && core_done && final_block;
  wire body_crc_ok = body_complete && bit_count == wire_bits + 12'd23 && next_data_crc == 0;

  wire flush = rst || stop || frame_start || overflow || reject_header || empty_end;
  reg published_bank;
  wire byte_ready = active && body && info_valid && bit_count < wire_bits && (&bit_count[2:0]);
  wire [7:0] decoded_byte = {info_bit, byte_shift};
  sle_phy_ft2_llr_fifo storage (
      .clk(clk),
      .flush(flush),
      .frame_start(frame_start),
      .cfg_slot(cfg_slot),
      .active(active),
      .soft_valid(soft_valid),
      .soft_bit(soft_bit),
      .uncoded_body(uncoded_body),
      .core_ready(core_ready),
      .block_start(block_start),
      .log_n(log_n),
      .overflow(overflow),
      .fifo_q_valid(fifo_q_valid),
      .fifo_q(fifo_q),
      .published_bank(published_bank),
      .byte_ready(byte_ready),
      .byte_index(bit_count[10:3]),
      .decoded_byte(decoded_byte),
      .rd_addr(rd_addr),
      .rd_data(rd_data)
  );

  sle_phy_polar_sc #(
      .GENERAL_K(0)
  ) decoder (
      .clk(clk),
      .rst(flush),
      .start(block_start),
      .log_n(log_n),
      .k(k),
      .frozen_one_11(1'b0),
      .llr_valid(fifo_q_valid && !uncoded_body),
      .llr(fifo_q),
      .llr_ready(core_ready),
      .busy(),
      .bit_valid(polar_valid),
      .bit_out(polar_bit),
      .done(polar_done)
  );

  wire n1024;
  wire [1:0] n512, n256, n128;
  wire [11:0] coded_bits;
  sle_phy_ft2_layout layout (
      .length(connection_length),
      .n1024(n1024),
      .n512(n512),
      .n256(n256),
      .n128(n128),
      .n64(),
      .coded_bits(coded_bits)
  );
  reg left1024;
  reg [1:0] left512, left256, left128;
  wire [3:0] next_log_n = left1024 ? 10 : left512 != 0 ? 9 :
                          left256 != 0 ? 8 : left128 != 0 ? 7 : 6;
  wire [10:0] capacity = left1024 ? 768 : left512 != 0 ? 382 :
                         left256 != 0 ? 189 : left128 != 0 ? 90 : 45;

  always @(posedge clk) begin
    block_start <= 0;
    schedule_block <= 0;
    candidate_start <= 0;
    candidate_abort <= 0;
    header_valid <= 0;
    wire_valid <= 0;
    air_end_valid <= 0;
    frame_done <= 0;
    crc24_present <= 0;
    crc24_ok <= 0;
    if (rst) begin
      active <= 0;
      published_bank <= 0;
      frame_valid <= 0;
    end else begin
      if (frame_pop) frame_valid <= 0;
      if (stop || overflow || reject_header) begin
        active <= 0;
        candidate_abort <= a2_mode && active;
      end else begin
        if (active && !frame_start) begin
          if ((empty_end || (finish_candidate && body_crc_ok)) && (!frame_valid || frame_pop)) begin
            published_bank <= !published_bank;
            frame_valid <= 1;
            frame_a2 <= 1;
            frame_header <= {8'd0, header_bits};
            frame_sync_sample <= a2_sync_sample;
            frame_last_sample <= control_last_sample_q;
          end
          // Hold the completed frame's physical end until its snapshot is published.
          if (soft_valid && soft_last && !body_complete) control_last_sample_q <= refined_center;
          if (soft_valid && soft_payload && soft_last) begin
            body_complete  <= 1;
            air_end_valid  <= 1;
            a2_last_sample <= refined_center;
          end
          if (info_valid) begin
            bit_count <= bit_count + 1'b1;
            if (!body) begin
              header_crc <= next_header_crc;
              if (bit_count < 28) header_bits <= {info_bit, header_bits[27:1]};
            end else begin
              byte_shift <= {info_bit, byte_shift[6:1]};
              crc24_remainder <= next_data_crc;
              if (byte_ready) begin
                wire_valid <= 1;
                wire_data  <= decoded_byte;
                wire_index <= bit_count[10:3];
              end
            end
          end
          if (header_end) begin
            header_valid <= 1;
            header_lqi   <= header_bits[7:0];
            header_info  <= header_bits[27:8];
            if (empty_end) begin
              active <= 0;
              air_end_valid <= 1;
              frame_done <= 1;
              a2_last_sample <= control_last_sample_q;
            end else begin
              body <= 1;
              bit_count <= 0;
              bits_left <= wire_bits + 12'd24;
              {left1024, left512, left256, left128} <= {n1024, n512, n256, n128};
              last_data_pos <= (uncoded_header ? uncoded_bits[11:1] : coded_bits[11:1]) - 1'b1;
              final_block <= uncoded_header;
              schedule_block <= !uncoded_header;
            end
          end else if (body && core_done) begin
            if (!final_block) schedule_block <= 1;
            else begin
              active <= 0;
              frame_done <= body_complete;
              candidate_abort <= !body_complete;
              crc24_present <= body_complete;
              crc24_ok <= body_crc_ok;
            end
          end
          if (schedule_block) begin
            log_n <= next_log_n;
            final_block <= bits_left <= {1'b0, capacity};
            k <= bits_left <= {1'b0, capacity} ? bits_left[10:0] : capacity;
            bits_left <= bits_left - capacity;
            case (next_log_n)
              10: left1024 <= 0;
              9: left512 <= left512 - 1'b1;
              8: left256 <= left256 - 1'b1;
              7: left128 <= left128 - 1'b1;
              default: ;
            endcase
            block_start <= 1;
          end
        end
        if (frame_start) begin
          candidate_abort <= active;
          candidate_start <= 1;
          a2_sync_sample <= refined_center;
          active <= 1;
          body <= 0;
          log_n <= 6;
          k <= 40;
          block_start <= 1;
          body_complete <= 0;
          last_data_pos <= 11'h7ff;
          bit_count <= 0;
          header_crc <= cfg_sync_word[11:0];
          crc24_remainder <= cfg_crc_init;
        end
      end
    end
  end
endmodule
