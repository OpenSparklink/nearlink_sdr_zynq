// SPDX-License-Identifier: AGPL-3.0-only
// Frame type 1: A1 or A2. No preamble, MIC calculation or modulation.
// Empty A2 (info[2]=1, length 0) is sync+header+CRC12 with no data part or
// body CRC: theoretically conformant inference (D-A2-CRC,
// knowledge/design/architecture.md), not A2-specific text.
// GB/T46803.1-2025 6.1.3.1 pp5-6 (BCH), 6.3.1.2/.3 pp11-12 (headers),
// 6.7.1 pp47-48 (CRC), 6.7.4 p51 (whitening); G2 Table6 pp13-14
// explicitly selects per-direction CRC24/CRC32 and init widths.
module sle_phy_frame_tx_bits (
    input wire clk,
    input wire rst,
    input wire cancel,
    input wire cfg_load,
    output wire cfg_ready,
    input wire cfg_connect,
    input wire [10:0] cfg_length,
    input wire [6:0] cfg_seed,
    input wire [23:0] cfg_lid,
    input wire cfg_crc32,
    input wire [31:0] cfg_crc_init,
    input wire [19:0] cfg_info,
    input wire s_valid,
    output wire s_ready,
    input wire [7:0] s_byte,
    input wire start,
    output wire start_ready,
    output wire loaded,
    output wire busy,
    output reg done,
    output wire m_valid,
    input wire m_ready,
    output reg m_bit,
    output wire m_last,
    output reg [14:0] m_index,
    output reg [14:0] frame_bit_count,
    output reg [31:0] reject_count,
    output reg [31:0] write_reject_count,
    output wire cfg_reject_event
);
  localparam [2:0] IDLE = 0,
        SYNC = 1, HEADER = 2, HEADER_CRC = 3, FETCH = 4, PAYLOAD = 5, BODY_CRC = 6;
  localparam [1:0] PREP_IDLE = 0, PREP_BCH = 1, PREP_CHECK = 2;
  reg [2:0] state;
  reg [1:0] prep_state;
  reg descriptor_valid, sync_ready, use_crc32, empty_nocrc;
  reg [10:0] length, written, read_addr;
  reg [19:0] info_shift;
  reg [ 6:0] white;
  reg [31:0] sync_word, crc_body;
  reg [11:0] crc12;
  reg [ 4:0] bit_index;
  (* ram_style = "block" *)reg [ 7:0] payload_ram[0:2047];
  reg [ 7:0] read_byte;

  // Serial calculation of (x^5 * Atilde) mod (x^5+x^2+1), MSB first.
  // Atilde = 1 + x^2*LID. After 26 clocks, BCH remainder forms bits 26..30.
  // Reverse Atilde on load so the same right rotation processes BCH (MSB
  // first), validates the sync word, and transmits it (LSB first). After 26
  // rotations the original 26 bits occupy [31:6]. Both reversals are wiring.
  function [25:0] reverse26(input [25:0] word);
    integer i;
    for (i = 0; i < 26; i = i + 1) reverse26[i] = word[25-i];
  endfunction
  wire [31:0] rotated_sync = {sync_word[0], sync_word[31:1]};
  wire [25:0] bch_data = reverse26(rotated_sync[31:6]);
  reg [4:0] bch_rem, prep_index;
  wire [4:0] bch_next = {bch_rem[3:0], 1'b0} ^ ((bch_rem[4] ^ sync_word[0]) ? 5'h05 : 5'h00);
  // Figure 3 initializes all five stages to one. Stage 4 is the output and
  // feeds back through XOR with stage 1 into stage 0.
  localparam [30:0] MSEQ31 = 31'h0dd4259f;
  wire [31:0] generated_sync = {1'b0, ({bch_next, bch_data} ^ MSEQ31)};
  reg check_previous, check_bad;
  reg [2:0] check_run;
  reg [5:0] check_transitions;
  wire check_changed = prep_index != 0 && sync_word[0] != check_previous;
  wire [5:0] transitions_next = check_transitions + {5'b0, check_changed};
  wire run_bad = prep_index != 0 && !check_changed && check_run >= 6;
  wire sync_reject = prep_state == PREP_CHECK && prep_index == 31 &&
        (check_bad || run_bad || transitions_next >= 26);

  wire control = rst || cancel;
  wire cfg_empty = cfg_connect && cfg_info[2] && cfg_length == 0 && cfg_info[19:9] == 0;
  wire cfg_bad = cfg_empty ? 1'b0 :
        cfg_connect ? (cfg_info[2] || cfg_length == 0 || cfg_info[19:9] != cfg_length) :
        (cfg_length > 255 || cfg_info[19:12] != cfg_length || cfg_crc32);
  assign busy = state != IDLE;
  assign cfg_ready = !busy && !control;
  wire new_cfg = cfg_load && cfg_ready && !cfg_bad;
  assign loaded = descriptor_valid && sync_ready && written == length;
  assign start_ready = loaded && !busy && !cfg_load && !control;
  assign s_ready = descriptor_valid && written < length && !busy && !cfg_load && !control;
  assign m_valid = !control && (state == SYNC || state == HEADER || state == HEADER_CRC ||
                                  state == PAYLOAD || state == BODY_CRC);
  assign m_last = m_valid && (empty_nocrc ? (state == HEADER_CRC && bit_index == 11) :
                                (state == BODY_CRC && bit_index == (use_crc32 ? 31 : 23)));
  wire emit_bit = m_valid && m_ready;
  wire payload_bit = read_byte[bit_index[2:0]];
  wire [31:0] body_next32 = {crc_body[30:0], 1'b0} ^
        ((crc_body[31] ^ payload_bit) ? 32'h04c11db7 : 32'd0);
  wire [23:0]
        body_next24 = {crc_body[22:0], 1'b0} ^ ((crc_body[23] ^ payload_bit) ? 24'h00065b : 24'd0);
  wire reject_request = cfg_load ? (!cfg_ready || cfg_bad) : (start && !start_ready);
  // Per-operation event at the rejecting edge, independent of diagnostic
  // saturation. Reset/cancel suppress it; accepted replacement suppresses
  // the old pending sync failure. A malformed new request still rejects.
  assign cfg_reject_event = !control &&
        ((cfg_load && (!cfg_ready || cfg_bad)) || (sync_reject && !new_cfg));

  always @(posedge clk) begin
    if (s_valid && s_ready) payload_ram[written] <= s_byte;
    if (!control && state == FETCH) read_byte <= payload_ram[read_addr];
  end
  always @* begin
    case (state)
      SYNC: m_bit = sync_word[0];
      HEADER: m_bit = info_shift[0] ^ white[6];
      HEADER_CRC: m_bit = crc12[11] ^ white[6];
      PAYLOAD: m_bit = payload_bit ^ white[6];
      BODY_CRC: m_bit = (use_crc32 ? crc_body[31] : crc_body[23]) ^ white[6];
      default: m_bit = 0;
    endcase
  end
  always @(posedge clk) begin
    if (rst) begin
      reject_count <= 0;
      write_reject_count <= 0;
    end else if (!cancel) begin
      // One rejected-operation cycle, even if an invalid request
      // coincides with a failed sync check; accepted reconfiguration
      // replaces the old pending check, so that old check is ignored.
      if ((reject_request || (sync_reject && !new_cfg)) && reject_count != 32'hffffffff)
        reject_count <= reject_count + 1'b1;
      if (s_valid && !s_ready && write_reject_count != 32'hffffffff)
        write_reject_count <= write_reject_count + 1'b1;
    end
    if (control) begin
      state <= IDLE;
      prep_state <= PREP_IDLE;
      descriptor_valid <= 0;
      sync_ready <= 0;
      use_crc32 <= 0;
      empty_nocrc <= 0;
      length <= 0;
      written <= 0;
      read_addr <= 0;
      info_shift <= 0;
      white <= 0;
      sync_word <= 0;
      crc_body <= 0;
      crc12 <= 0;
      bit_index <= 0;
      m_index <= 0;
      frame_bit_count <= 0;
      bch_rem <= 0;
      prep_index <= 0;
      check_previous <= 0;
      check_bad <= 0;
      check_run <= 0;
      check_transitions <= 0;
      done <= 0;
    end else begin
      done <= 0;
      if (new_cfg) begin
        descriptor_valid <= 1;
        length <= cfg_length;
        written <= 0;
        // A descriptor is consumed once. Initialize the serializer in place.
        info_shift <= cfg_info;
        white <= cfg_seed;
        use_crc32 <= cfg_connect && cfg_crc32;
        empty_nocrc <= cfg_empty;
        crc_body <= cfg_connect ? (cfg_crc32 ? cfg_crc_init : {8'd0, cfg_crc_init[23:0]}) :
                    32'h00555555;
        frame_bit_count <= cfg_empty ? 15'd64 : {1'b0, cfg_length, 3'b0} +
                    ((cfg_connect && cfg_crc32) ? 15'd96 : 15'd88);
        sync_ready <= !cfg_connect;
        if (cfg_connect) begin
          sync_word <= {6'd0, reverse26({cfg_lid, 2'b01})};
          bch_rem <= 0;
          prep_index <= 0;
          prep_state <= PREP_BCH;
        end else begin
          sync_word  <= 32'h5a2bda62;
          prep_state <= PREP_IDLE;
        end
      end else begin
        // A complete 32-cycle check restores the word before start.
        if (prep_state != PREP_IDLE || (emit_bit && state == SYNC)) sync_word <= rotated_sync;
        if (prep_state == PREP_BCH) begin
          bch_rem <= bch_next;
          prep_index <= prep_index + 1'b1;
          if (prep_index == 25) begin
            sync_word <= generated_sync;
            check_bad <= generated_sync == 32'h5a2bda62;
            check_previous <= 0;
            check_run <= 0;
            check_transitions <= 0;
            prep_index <= 0;
            prep_state <= PREP_CHECK;
          end
        end else if (prep_state == PREP_CHECK) begin
          check_previous <= sync_word[0];
          check_transitions <= transitions_next;
          if (prep_index == 0 || check_changed) check_run <= 1;
          else if (check_run < 7) check_run <= check_run + 1'b1;
          if (run_bad) check_bad <= 1;
          prep_index <= prep_index + 1'b1;
          if (prep_index == 31) begin
            prep_state <= PREP_IDLE;
            sync_ready <= !sync_reject;
            if (sync_reject) descriptor_valid <= 0;
          end
        end
        if (start && start_ready) begin
          state <= SYNC;
          crc12 <= sync_word[11:0];
          bit_index <= 0;
          read_addr <= 0;
          m_index <= 0;
        end
        if (s_valid && s_ready) written <= written + 1'b1;
      end
      // Busy config/start requests are rejected without stalling output.
      if (state == FETCH) begin
        state <= PAYLOAD;
        bit_index <= 0;
      end
      if (emit_bit) begin
        bit_index <= bit_index + 1'b1;
        m_index   <= m_index + 1'b1;
        if (state != SYNC) white <= {white[5:0], 1'b0} ^ (white[6] ? 7'h11 : 7'd0);
        case (state)
          SYNC: begin
            if (bit_index == 31) begin
              state <= HEADER;
              bit_index <= 0;
            end
          end
          HEADER: begin
            info_shift <= {1'b0, info_shift[19:1]};
            crc12 <= {crc12[10:0], 1'b0} ^ ((crc12[11] ^ info_shift[0]) ? 12'h80f : 12'd0);
            if (bit_index == 19) begin
              state <= HEADER_CRC;
              bit_index <= 0;
            end
          end
          HEADER_CRC: begin
            crc12 <= {crc12[10:0], 1'b0};
            if (m_last) begin
              state <= IDLE;
              descriptor_valid <= 0;
              done <= 1;
            end else if (bit_index == 11) begin
              state <= length == 0 ? BODY_CRC : FETCH;
              bit_index <= 0;
            end
          end
          PAYLOAD: begin
            crc_body <= use_crc32 ? body_next32 : {8'd0, body_next24};
            if (bit_index == 7) begin
              bit_index <= 0;
              if (read_addr == length - 1'b1) state <= BODY_CRC;
              else begin
                read_addr <= read_addr + 1'b1;
                state <= FETCH;
              end
            end
          end
          BODY_CRC: begin
            crc_body <= use_crc32 ? {crc_body[30:0], 1'b0} : {8'd0, crc_body[22:0], 1'b0};
            if (m_last) begin
              state <= IDLE;
              descriptor_valid <= 0;
              done <= 1;
            end
          end
          default: state <= IDLE;
        endcase
      end
    end
  end
endmodule
