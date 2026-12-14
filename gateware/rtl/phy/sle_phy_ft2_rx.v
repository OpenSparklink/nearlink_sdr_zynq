// SPDX-License-Identifier: AGPL-3.0-only
// The passive-only instantiation remains wired in the transport.
module sle_phy_ft2_rx (
    input wire clk,
    rst,
    enable,
    cancel,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [63:0] s_sample,
    input wire frame_pop,
    input wire [7:0] rd_addr,
    output wire [7:0] rd_data,
    output wire frame_valid,
    output wire [35:0] frame_header,
    output wire [63:0] frame_sync_sample,
    frame_last_sample,
    output wire [31:0] header_errors,
    data_errors,
    dropped_frames
);
  assign rd_data = 0;
  assign frame_valid = 0;
  assign frame_header = 0;
  assign frame_sync_sample = 0;
  assign frame_last_sample = 0;
  assign header_errors = 0;
  assign data_errors = 0;
  assign dropped_frames = 0;
endmodule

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
    output reg [7:0] rd_data,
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
  // Normalize the fixed 16 MS/s radio stream to eight samples/symbol.
  // 1M decimates by two with a centered [1,2,1] anti-alias filter.
  // 4M interpolates a midpoint between raw samples, then emits the raw point
  // on the following processing clock. Abort a candidate on input overrun.
  reg signed [15:0] prior_i, prior_q, older_i, older_q;
  reg [63:0] prior_tag;
  reg have_one, have_two, raw_pending;
  always @(posedge clk) begin
    if (rst || stop) begin
      have_one <= 0;
      have_two <= 0;
      raw_pending <= 0;
    end else begin
      raw_pending <= rate == 2 && s_valid;
      if (s_valid) begin
        have_one  <= 1;
        have_two  <= have_one;
        prior_i   <= s_i;
        prior_q   <= s_q;
        prior_tag <= s_sample;
        older_i   <= prior_i;
        older_q   <= prior_q;
      end
    end
  end
  wire signed [17:0] filtered_i = s_i + older_i + ($signed(prior_i) <<< 1);
  wire signed [17:0] filtered_q = s_q + older_q + ($signed(prior_q) <<< 1);
  wire signed [16:0] mid_i = s_i + prior_i, mid_q = s_q + prior_q;
  wire interp = rate == 2;
  wire decimate = rate == 0;
  wire midpoint = interp && s_valid && have_one;
  wire rate_valid = decimate ? s_valid && have_two && s_sample[0] :
                    interp ? midpoint || raw_pending : s_valid;
  wire signed [15:0] input_i = decimate ? filtered_i[17:2] :
                                interp ? (midpoint ? mid_i[16:1] : prior_i) : s_i;
  wire signed [15:0] input_q = decimate ? filtered_q[17:2] :
                                interp ? (midpoint ? mid_q[16:1] : prior_q) : s_q;
  wire [63:0] input_tag = interp || decimate ? prior_tag : s_sample;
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
      .cancel(cancel || reject_header || overflow || empty_end || (interp && s_valid && raw_pending)),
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
  reg [6:0] byte_shift, white;
  reg block_start, schedule_block, final_block;
  reg [ 3:0] log_n;
  reg [10:0] k;
  wire core_ready, polar_valid, polar_bit, polar_done;
  wire uncoded_header = header_bits[3:0] == 8;
  wire uncoded_body = body && uncoded_header;
  reg signed [7:0] fifo_q;
  reg fifo_q_valid;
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
  reg [10:0] write_ptr, read_ptr, reads_left;
  wire full = (write_ptr[9:0] == read_ptr[9:0]) && (write_ptr[10] != read_ptr[10]);
  wire read_issue = active && (uncoded_body || (core_ready && reads_left != 0)) && write_ptr != read_ptr;
  wire write_issue = active && soft_valid;
  assign overflow = write_issue && full;
  wire flush = rst || stop || frame_start || overflow || reject_header || empty_end;
  reg signed [7:0] fifo[0:1023];
  always @(posedge clk) begin
    if (frame_start) white <= {1'b1, cfg_slot};
    else if (write_issue) white <= {white[5:0], 1'b0} ^ (white[6] ? 7'h11 : 7'h00);
    if (write_issue && !full) fifo[write_ptr[9:0]] <= white[6] ? -soft_bit : soft_bit;
    if (read_issue) fifo_q <= fifo[read_ptr[9:0]];
    if (flush) begin
      write_ptr <= 0;
      read_ptr <= 0;
      reads_left <= 0;
      fifo_q_valid <= 0;
    end else begin
      if (write_issue) write_ptr <= write_ptr + 1'b1;
      if (read_issue) read_ptr <= read_ptr + 1'b1;
      if (block_start) reads_left <= 11'd1 << log_n;
      else if (read_issue && !uncoded_body) reads_left <= reads_left - 1'b1;
      fifo_q_valid <= read_issue;
    end
  end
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

  reg published_bank;
  reg [7:0] payload[0:511];
  wire byte_ready = active && body && info_valid && bit_count < wire_bits && (&bit_count[2:0]);
  wire [7:0] decoded_byte = {info_bit, byte_shift};
  always @(posedge clk) begin
    rd_data <= payload[{published_bank, rd_addr}];
    if (byte_ready) payload[{!published_bank, bit_count[10:3]}] <= decoded_byte;
  end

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

// Rolling 32-symbol energy at each of the 16 ADC phases. A phase is updated
// once per symbol. The 512-sample history needs no reset; entries are only
// subtracted after every location has been overwritten in this acquisition.
module sle_phy_ft2_eye_phase (
    input wire clk,
    clear,
    valid,
    input wire signed [15:0] i_sample,
    q_sample,
    input wire [3:0] phase,
    input wire [2:0] center_phase,
    output wire signed [1:0] adjust
);
  reg [3:0] valid_pipe;
  reg [3:0] phase1, phase2, phase3, phase4;
  reg signed [23:0] i2, q2;
  reg [23:0] power2, power3, old3;
  reg [8:0] position;
  reg full, subtract3;
  (* ram_style="block" *) reg [23:0] history[0:511];
  reg signed [24:0] delta4;
  // Accepted raw samples advance by one phase. At phase p, the most
  // recent energies are p-1, p-2 and p-3. The feedback tap is p-16.
  // Only valid samples shift; the first turn masks stale SRL contents.
  reg [28:0] recent, middle, oldest;
  reg [28:0] history_tail[0:12];
  reg [4:0] warm;
  wire [28:0] prior_energy = warm[4] ? history_tail[12] : 29'd0;
  wire [28:0] next_energy = prior_energy + {{4{delta4[24]}}, delta4};
  integer tap;
  always @(posedge clk) begin
    if (valid_pipe[3]) begin
      history_tail[0] <= oldest;
      for (tap = 1; tap < 13; tap = tap + 1) history_tail[tap] <= history_tail[tap-1];
    end
    if (clear) begin
      warm   <= 0;
      recent <= 0;
      middle <= 0;
      oldest <= 0;
    end else if (valid_pipe[3]) begin
      if (!warm[4]) warm <= warm + 1'b1;
      recent <= next_energy;
      middle <= recent;
      oldest <= middle;
    end
  end
  reg [1:0] corrections[0:7];
  reg [28:0] left, center, right;
  reg [2:0] compare_phase;
  reg compare_valid;
  assign adjust = corrections[center_phase];
  integer k;
  always @(posedge clk) begin
    i2 <= $signed(i_sample[15:4]) * $signed(i_sample[15:4]);
    q2 <= $signed(q_sample[15:4]) * $signed(q_sample[15:4]);
    power2 <= $unsigned(i2) + $unsigned(q2);
    phase1 <= phase;
    phase2 <= phase1;
    phase3 <= phase2;
    phase4 <= phase3;
    if (valid_pipe[1]) begin
      history[position] <= power2;
      old3 <= history[position];
      power3 <= power2;
      subtract3 <= full;
    end
    delta4 <= $signed({1'b0, power3}) - (subtract3 ? $signed({1'b0, old3}) : 25'sd0);
    if (clear) begin
      position <= 0;
      full <= 0;
      valid_pipe <= 0;
      compare_valid <= 0;
      for (k = 0; k < 8; k = k + 1) corrections[k] <= 0;
    end else begin
      valid_pipe <= {valid_pipe[2:0], valid};
      if (valid_pipe[1]) begin
        position <= position + 1'b1;
        if (&position) full <= 1;
      end
      // Read all three accumulators after their common symbol has landed.
      compare_valid <= valid_pipe[3] && !phase4[0];
      if (valid_pipe[3] && !phase4[0]) begin
        center <= middle;
        left <= oldest;
        right <= recent;
        compare_phase <= phase4[3:1] - 1'b1;
      end
      if (compare_valid) begin
        if (left > center && left > right) corrections[compare_phase] <= -2'sd1;
        else if (right > center && right > left) corrections[compare_phase] <= 2'sd1;
        else corrections[compare_phase] <= 0;
      end
    end
  end
endmodule
