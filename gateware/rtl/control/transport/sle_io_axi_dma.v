// SPDX-License-Identifier: AGPL-3.0-only
// A single outstanding AXI3 burst. The transport owns all radio/session state;
// DMA moves public descriptors and payloads and publishes completion receipts.
module sle_io_axi_dma #(
    parameter integer COUNTERS = 0
) (
    input wire clk,
    input wire resetn,
    input wire sq_inhibit,
    input wire mmio_write,
    input wire [5:0] mmio_waddr,
    input wire [31:0] mmio_wdata,
    input wire [5:0] mmio_raddr,
    output reg [31:0] mmio_rdata,
    output reg mmio_error,
    output reg enable,
    output wire quiet,
    output reg axi_error,
    output wire cq_irq_ready,
    input wire result_pending,
    input wire result_busy,
    output wire stage_write,
    output reg [9:0] stage_addr,
    output wire [31:0] stage_data,
    output wire [2:0] transport_op,
    output wire transport_request,
    input wire transport_ready,
    output reg [31:0] sequence_id,
    output wire [31:0] request_bytes,
    output reg slot_index,
    output reg [15:0] slot_generation,
    input wire slot_already_released,
    input wire transport_done,
    input wire [3:0] transport_code,
    input wire [4:0] transport_reject,
    input wire result_word_valid,
    input wire [3:0] result_word_index,
    input wire [31:0] result_word,
    output wire response_read,
    output wire [9:0] response_addr,
    input wire [31:0] response_data,
    output wire [0:0] m_axi_dma_awid,
    output wire [31:0] m_axi_dma_awaddr,
    output wire [3:0] m_axi_dma_awlen,
    output wire [2:0] m_axi_dma_awsize,
    output wire [1:0] m_axi_dma_awburst,
    output wire [1:0] m_axi_dma_awlock,
    output wire [3:0] m_axi_dma_awcache,
    output wire [2:0] m_axi_dma_awprot,
    output wire [3:0] m_axi_dma_awqos,
    output wire m_axi_dma_awvalid,
    input wire m_axi_dma_awready,
    output wire [0:0] m_axi_dma_wid,
    output wire [63:0] m_axi_dma_wdata,
    output wire [7:0] m_axi_dma_wstrb,
    output wire m_axi_dma_wlast,
    output wire m_axi_dma_wvalid,
    input wire m_axi_dma_wready,
    input wire [0:0] m_axi_dma_bid,
    input wire [1:0] m_axi_dma_bresp,
    input wire m_axi_dma_bvalid,
    output wire m_axi_dma_bready,
    output wire [0:0] m_axi_dma_arid,
    output wire [31:0] m_axi_dma_araddr,
    output wire [3:0] m_axi_dma_arlen,
    output wire [2:0] m_axi_dma_arsize,
    output wire [1:0] m_axi_dma_arburst,
    output wire [1:0] m_axi_dma_arlock,
    output wire [3:0] m_axi_dma_arcache,
    output wire [2:0] m_axi_dma_arprot,
    output wire [3:0] m_axi_dma_arqos,
    output wire m_axi_dma_arvalid,
    input wire m_axi_dma_arready,
    input wire [0:0] m_axi_dma_rid,
    input wire [63:0] m_axi_dma_rdata,
    input wire [1:0] m_axi_dma_rresp,
    input wire m_axi_dma_rlast,
    input wire m_axi_dma_rvalid,
    output wire m_axi_dma_rready,
    output reg drained
);
  localparam IDLE=0, SQ_START=1, TX_START=2, READ_ADDR=3, READ_DATA=4,
    READ_LOW=5, READ_HIGH=6, SQ_CHECK=7, CMD_REQ=8, CMD_WAIT=9,
    TIME_REQ=10, TIME_WAIT=11, RESULT_REQ=12, RESULT_WAIT=13,
    RESULT_CHECK=14, RX_REQ=15, RX_WAIT=16, RX_START=17, WRITE_ADDR=18,
    WRITE_PREP=19, WRITE_LOW=20, WRITE_HIGH=21, WRITE_DATA=22, WRITE_RESP=23,
    RELEASE_REQ=24, RELEASE_WAIT=25, CQ_START=26, ACK_REQ=27, ACK_WAIT=28,
    COMPLETE=29, FAILED=30, READ_NEXT=31, WRITE_NEXT=32;
  reg [5:0] state;
  reg read_last;
  reg [19:0] base_page, active_page, address_page;
  reg [11:0] address_offset;
  reg [6:0] sq_tail, cq_tail;
  reg [4:0] rx_head, rx_tail;
  reg [7:0] coal_count;
  reg [15:0] coal_timeout, coal_elapsed, sq_completed_count, cq_written_count;
  reg [6:0] coal_ticks;
  // Each completion count includes the six-bit ring index and its wrap phase.
  wire [6:0] sq_head = sq_completed_count[6:0];
  wire [6:0] cq_head = cq_written_count[6:0];
  wire [6:0] cq_pending = cq_head - cq_tail;
  wire [4:0] rx_pending = rx_head - rx_tail;
  wire cq_full = cq_pending >= 64;
  wire rx_pool_full = rx_pending >= 16;
  wire run = enable && !axi_error &&
      !(mmio_write && mmio_waddr == 'h04 && mmio_wdata == 0);
  wire reading = state >= READ_ADDR && state <= READ_HIGH;
  wire writing = state >= WRITE_ADDR && state <= WRITE_RESP;
  reg commit_pending;
  wire start_result = run && !cq_full && transport_ready && result_pending;
  wire start_sq = run && !sq_inhibit && !cq_full && transport_ready && !result_pending &&
      sq_head != sq_tail;
  // Drop the certificate on the admission edge. Only a settled idle engine
  // can reassert it, after B, result ACK and retirement. Disable or an AXI
  // failure still allows the host to reset the ring and retry a held result.
  always @(posedge clk)
    if (!resetn) drained <= 1;
    else drained <= state == FAILED || (state == IDLE && !start_sq && !(enable && result_busy));
  assign quiet = drained;
  wire ar_outstanding = reading && state != READ_ADDR && !(state == READ_LOW && read_last) &&
      !(state == READ_HIGH && read_last);
  wire aw_outstanding = writing && state != WRITE_ADDR;
  assign cq_irq_ready = cq_pending != 0 &&
      (cq_pending >= (coal_count == 0 ? 8'd1 : coal_count) ||
       (coal_timeout != 0 && coal_elapsed >= coal_timeout));
  always @* begin
    mmio_rdata = 0;
    case (mmio_raddr)
      'h00: mmio_rdata = 32'h00010000;
      'h04: mmio_rdata = {31'd0, enable};
      'h08:
      mmio_rdata = {
        16'd0,
        3'd0,
        aw_outstanding,
        3'd0,
        ar_outstanding,
        2'd0,
        rx_pool_full,
        cq_full,
        axi_error,
        quiet,
        state != IDLE && state != FAILED,
        enable
      };
      'h0c: mmio_rdata = {base_page, 12'd0};
      'h10: mmio_rdata = sq_tail;
      'h14: mmio_rdata = sq_head;
      'h18: mmio_rdata = cq_head;
      'h1c: mmio_rdata = cq_tail;
      'h20: mmio_rdata = rx_tail;
      'h24: mmio_rdata = rx_head;
      'h28: mmio_rdata = {8'd0, coal_timeout, coal_count};
      'h2c: mmio_rdata = {cq_written_count, sq_completed_count};
      default: ;
    endcase
    mmio_error = 0;
    case (mmio_waddr)
      'h04:
      mmio_error = (mmio_wdata[0] && base_page == 0) ||
          (mmio_wdata[1] && (enable || !quiet || mmio_wdata[0])) || |mmio_wdata[31:2];
      'h0c: mmio_error = enable || mmio_wdata[11:0] != 0;
      'h10, 'h1c: mmio_error = |mmio_wdata[31:7];
      'h20: mmio_error = |mmio_wdata[31:5];
      'h28: mmio_error = |mmio_wdata[31:24];
      default: mmio_error = 1;
    endcase
  end
  wire reset_ring = mmio_write && !mmio_error && mmio_waddr == 'h04 && mmio_wdata[1];

  reg [1:0] sq_op;
  reg [3:0] tx_slot;
  // SQ/TX and result/RX transfers never overlap.
  reg [9:0] payload_words;
  reg [3:0] desc_words;
  reg sq_invalid;
  reg [3:0] beat;
  reg [3:0] burst_len;
  reg [63:0] read_beat;
  reg read_sq, write_cq;
  reg rx_valid, result_rx, result_frame;
  reg from_sq;
  reg [2:0] cq_kind;
  reg [31:0] cq_info, cq_status;
  (* ram_style = "distributed" *) reg [31:0] cq_words[0:15];
  reg [31:0] cq_word;
  reg [63:0] write_beat;
  reg [7:0] write_strobes;
  wire [9:0] sq_payload_words = m_axi_dma_rdata[59:50] + (|m_axi_dma_rdata[49:48]);
  wire [9:0] slot_words = {1'b0, result_word[10:2]} + (|result_word[1:0]);
  wire [4:0] page_offset = state == TX_START ? 5'd2 + {2'd0,tx_slot[3:1]} :
      state == RX_START ? 5'd10 + {2'd0,rx_head[3:1]} : {4'd0,state == CQ_START};
  // Only nonempty payloads enter TX_START/RX_START. A 2 KiB slot has
  // sixteen 128-byte bursts, each with sixteen 64-bit beats.
  wire [8:0] last_word = payload_words[8:0] - 1'b1;
  wire last_burst = address_offset[10:7] == last_word[8:5];
  wire [3:0] next_burst = address_offset[10:7] + 1'b1;
  wire [3:0] first_len = last_word[8:5] == 0 ? last_word[4:1] : 4'd15;
  wire [3:0] next_len = next_burst == last_word[8:5] ? last_word[4:1] : 4'd15;
  wire [9:0] request_words = {6'd0, desc_words} + payload_words;
  assign request_bytes = {20'd0, request_words, 2'd0};
  assign stage_write = (state == READ_LOW || state == READ_HIGH) &&
      (read_sq ? beat >= 2 && stage_addr < {6'd0,desc_words} : stage_addr < request_words) && !axi_error;
  assign stage_data = state == READ_LOW ? read_beat[31:0] : read_beat[63:32];
  assign transport_op = state == CMD_REQ ? 3'd1 : state == TIME_REQ ? 3'd2 :
      state == RESULT_REQ ? 3'd3 : state == RX_REQ ? 3'd4 : state == RELEASE_REQ ? 3'd5 : 3'd6;
  assign transport_request = (run && ((!sq_inhibit && (state == CMD_REQ || state == TIME_REQ)) ||
      state == RESULT_REQ || state == RX_REQ || state == RELEASE_REQ)) || state == ACK_REQ;

  assign m_axi_dma_awid = 0;
  assign m_axi_dma_awaddr = {address_page, address_offset};
  assign m_axi_dma_awlen = burst_len;
  assign m_axi_dma_awsize = 3'b011;
  assign m_axi_dma_awburst = 2'b01;
  assign m_axi_dma_awlock = 0;
  assign m_axi_dma_awcache = 4'b0011;
  assign m_axi_dma_awprot = 0;
  assign m_axi_dma_awqos = 0;
  assign m_axi_dma_awvalid = state == WRITE_ADDR;
  assign m_axi_dma_wid = 0;
  assign m_axi_dma_wdata = write_beat;
  assign m_axi_dma_wstrb = write_strobes;
  assign m_axi_dma_wlast = beat == burst_len;
  assign m_axi_dma_wvalid = state == WRITE_DATA;
  assign m_axi_dma_bready = state == WRITE_RESP;
  assign m_axi_dma_arid = 0;
  assign m_axi_dma_araddr = {address_page, address_offset};
  assign m_axi_dma_arlen = burst_len;
  assign m_axi_dma_arsize = 3'b011;
  assign m_axi_dma_arburst = 2'b01;
  assign m_axi_dma_arlock = 0;
  assign m_axi_dma_arcache = 4'b0011;
  assign m_axi_dma_arprot = 0;
  assign m_axi_dma_arqos = 0;
  assign m_axi_dma_arvalid = state == READ_ADDR;
  assign m_axi_dma_rready = state == READ_DATA;

  // RX bursts start on 128-byte boundaries within a 2 KiB slot. Skip the
  // four header words and prefetch the upper word while taking the lower.
  wire high_word = state == WRITE_LOW;
  assign response_read = !write_cq && (state == WRITE_PREP || high_word);
  assign response_addr = 10'd4 + {1'b0, address_offset[10:7], beat, high_word};
  wire partial_rx_beat = !write_cq && payload_words[0] && last_burst && beat == burst_len;

  // A CQ entry is one burst. Its sequence is the current SQ token or the
  // low half of saved result word 7, which survives the RX payload copy.
  wire [3:0] cq_index = {beat[2:0], high_word};
  wire [3:0] cq_saved_index = cq_index == 1 ? 4'd7 : cq_index - 4'd4;
  wire [31:0] cq_saved_word = cq_words[cq_saved_index];
  always @(posedge clk) begin
    case (cq_index)
      0: cq_word <= {29'd0, cq_kind};
      1: cq_word <= from_sq ? sequence_id : {16'd0, cq_saved_word[15:0]};
      2: cq_word <= cq_status;
      3: cq_word <= cq_info;
      15: cq_word <= 32'h32435100 | {31'd0, cq_head[6]};
      12, 13: cq_word <= (cq_kind == 5 || (cq_kind == 3 && COUNTERS)) ? cq_saved_word : 32'd0;
      14: cq_word <= cq_kind == 3 && COUNTERS ? cq_saved_word : 32'd0;
      default: cq_word <= cq_kind == 1 ? 32'd0 : cq_saved_word;
    endcase
    if (result_word_valid && (state == RESULT_WAIT || state == TIME_WAIT))
      cq_words[result_word_index] <= result_word;
  end

  always @(posedge clk) begin
    if (!resetn) begin
      enable <= 0;
      base_page <= 0;
      coal_count <= 1;
      coal_timeout <= 0;
    end else if (mmio_write && !mmio_error) begin
      case (mmio_waddr)
        'h04: enable <= mmio_wdata[0];
        'h0c: base_page <= mmio_wdata[31:12];
        'h28: begin
          coal_count   <= mmio_wdata[7:0];
          coal_timeout <= mmio_wdata[23:8];
        end
        default: ;
      endcase
    end
    if (!resetn || reset_ring) begin
      state <= IDLE;
      commit_pending <= 0;
      sq_tail <= 0;
      cq_tail <= 0;
      rx_head <= 0;
      rx_tail <= 0;
      axi_error <= 0;
      sq_completed_count <= 0;
      cq_written_count <= 0;
      coal_ticks <= 0;
      coal_elapsed <= 0;
    end else begin
      if (mmio_write && !mmio_error) begin
        case (mmio_waddr)
          'h10: sq_tail <= mmio_wdata[6:0];
          'h1c: cq_tail <= mmio_wdata[6:0];
          'h20: rx_tail <= mmio_wdata[4:0];
          default: ;
        endcase
      end
      if (cq_pending == 0) begin
        coal_ticks   <= 0;
        coal_elapsed <= 0;
      end else if (coal_elapsed != 16'hffff) begin
        if (coal_ticks == 82) begin
          coal_ticks   <= 0;
          coal_elapsed <= coal_elapsed + 1'b1;
        end else coal_ticks <= coal_ticks + 1'b1;
      end
      if (state == SQ_START || state == TX_START || state == RX_START || state == CQ_START)
        address_page <= active_page + {15'd0, page_offset};
      // Unsubmitted work can be fetched again after STOP or disable. Work
      // that changed the transport finishes with a receipt in its original ring.
      if ((!run || (sq_inhibit && from_sq)) && !commit_pending &&
          (state == SQ_START || state == SQ_CHECK || state == TX_START ||
           state == READ_NEXT || state == CMD_REQ || state == TIME_REQ ||
           state == RESULT_REQ || state == RESULT_CHECK || state == RX_REQ ||
           state == RX_START || state == WRITE_NEXT || state == RELEASE_REQ || state == CQ_START))
        state <= IDLE;
      else
        case (state)
          IDLE:
          if (start_result || start_sq) begin
            active_page <= base_page;
            rx_valid <= 0;
            cq_status <= 0;
            cq_info <= 0;
            from_sq <= 0;
            // Give receipts priority so the radio can re-use its slots.
            if (start_result) state <= RESULT_REQ;
            else begin
              from_sq <= 1;
              state   <= SQ_START;
            end
          end
          SQ_START: begin
            read_sq <= 1;
            address_offset <= {sq_head[5:0], 6'd0};
            burst_len <= 7;
            beat <= 0;
            stage_addr <= 0;
            state <= READ_ADDR;
          end
          TX_START: begin
            read_sq <= 0;
            address_offset <= {tx_slot[0], 11'd0};
            burst_len <= first_len;
            beat <= 0;
            stage_addr <= {6'd0, desc_words};
            state <= READ_ADDR;
          end
          READ_ADDR: if (m_axi_dma_arready) state <= READ_DATA;
          READ_DATA:
          if (m_axi_dma_rvalid) begin
            if (m_axi_dma_rresp != 0 || m_axi_dma_rid != 0 ||
              m_axi_dma_rlast != (beat == burst_len))
              axi_error <= 1;
            read_beat <= m_axi_dma_rdata;
            read_last <= m_axi_dma_rlast;
            if (read_sq && beat == 0) begin
              sequence_id <= m_axi_dma_rdata[31:0];
              sq_op <= m_axi_dma_rdata[33:32];
              tx_slot <= m_axi_dma_rdata[43:40];
              payload_words <= sq_payload_words;
              sq_invalid <= |m_axi_dma_rdata[47:45] || |m_axi_dma_rdata[39:34] ||
                (m_axi_dma_rdata[33:32] == 1 &&
                 (m_axi_dma_rdata[63:48] > 2048 ||
                  (!m_axi_dma_rdata[44] && m_axi_dma_rdata[63:48] != 0)));
            end
            if (read_sq && beat == 1) begin
              desc_words <= m_axi_dma_rdata[5:2];
              sq_invalid <= sq_invalid || |m_axi_dma_rdata[63:32] ||
                (sq_op == 1 && (m_axi_dma_rdata[31:0] < 16 ||
                 m_axi_dma_rdata[31:0] > 48 || m_axi_dma_rdata[1:0] != 0));
            end
            state <= READ_LOW;
          end
          READ_LOW: begin
            if (!read_sq || beat >= 2) stage_addr <= stage_addr + 1'b1;
            state <= READ_HIGH;
          end
          READ_HIGH: begin
            if (!read_sq || beat >= 2) stage_addr <= stage_addr + 1'b1;
            if (!read_last) begin
              beat  <= beat + 1'b1;
              state <= READ_DATA;
            end else if (axi_error) state <= FAILED;
            else if (read_sq) state <= SQ_CHECK;
            else if (last_burst) state <= CMD_REQ;
            else begin
              address_offset[10:7] <= next_burst;
              burst_len <= next_len;
              beat <= 0;
              // A burst boundary is a STOP/disable admission point.
              state <= READ_NEXT;
            end
          end
          READ_NEXT: state <= READ_ADDR;
          SQ_CHECK: begin
            cq_kind <= 1;
            if (sq_invalid || (sq_op != 1 && sq_op != 2)) begin
              cq_status <= 1;
              state <= CQ_START;
            end else if (sq_op == 2) begin
              cq_kind <= 5;
              state   <= TIME_REQ;
            end else if (payload_words != 0) state <= TX_START;
            else state <= CMD_REQ;
          end
          CMD_REQ:
          if (transport_request && transport_ready) begin
            commit_pending <= 1;
            state <= CMD_WAIT;
          end
          CMD_WAIT:
          if (transport_done) begin
            cq_status <= {28'd0, transport_code};
            cq_info <= {27'd0, transport_reject};
            state <= CQ_START;
          end
          TIME_REQ:
          if (transport_request && transport_ready) begin
            commit_pending <= 1;
            state <= TIME_WAIT;
          end
          TIME_WAIT: if (transport_done) state <= CQ_START;
          RESULT_REQ: if (transport_request && transport_ready) state <= RESULT_WAIT;
          RESULT_WAIT: begin
            if (result_word_valid) begin
              case (result_word_index)
                0: begin
                  result_rx <= result_word[27:26] == 1;
                  result_frame <= result_word[28];
                  cq_kind <= result_word[27:26] == 1 ? 3'd3 : result_word[27:26] == 2 ? 3'd4 : 3'd2;
                end
                5: slot_generation <= result_word[15:0];
                6: slot_index <= result_word[31];
                default: ;
              endcase
            end
            if (transport_done) begin
              if (transport_code != 0) begin
                axi_error <= 1;
                state <= FAILED;
              end else state <= RESULT_CHECK;
            end
          end
          RESULT_CHECK: begin
            // A failed CQ write can leave a receipt queued after payload release.
            // After ring reset that receipt can be acknowledged with no RX pool slot.
            if (!result_rx || !result_frame || slot_already_released) state <= CQ_START;
            else if (!rx_pool_full) state <= RX_REQ;
          end
          RX_REQ: if (transport_request && transport_ready) state <= RX_WAIT;
          RX_WAIT: begin
            if (result_word_valid) begin
              if (result_word_index == 1) begin
                cq_status <= {1'b1, 3'd0, rx_head[3:0], 10'd0, result_word[13:0]};
                payload_words <= slot_words;
              end
              if (result_word_index == 3) cq_info <= result_word;
            end
            if (transport_done) begin
              if (transport_code != 0) begin
                axi_error <= 1;
                state <= FAILED;
              end else begin
                rx_valid <= 1;
                state <= payload_words == 0 ? RELEASE_REQ : RX_START;
              end
            end
          end
          RX_START: begin
            write_cq <= 0;
            address_offset <= {rx_head[0], 11'd0};
            burst_len <= first_len;
            beat <= 0;
            state <= WRITE_ADDR;
          end
          CQ_START: begin
            write_cq <= 1;
            address_offset <= {cq_head[5:0], 6'd0};
            burst_len <= 7;
            beat <= 0;
            state <= WRITE_ADDR;
          end
          WRITE_ADDR: if (m_axi_dma_awready) state <= WRITE_PREP;
          WRITE_PREP: state <= WRITE_LOW;
          WRITE_LOW: begin
            write_beat[31:0] <= write_cq ? cq_word : response_data;
            write_strobes[3:0] <= 4'hf;
            state <= WRITE_HIGH;
          end
          WRITE_HIGH: begin
            write_beat[63:32] <= write_cq ? cq_word : response_data;
            write_strobes[7:4] <= partial_rx_beat ? 4'h0 : 4'hf;
            state <= WRITE_DATA;
          end
          WRITE_DATA:
          if (m_axi_dma_wready) begin
            if (beat == burst_len) state <= WRITE_RESP;
            else begin
              beat  <= beat + 1'b1;
              state <= WRITE_PREP;
            end
          end
          WRITE_RESP:
          if (m_axi_dma_bvalid) begin
            if (m_axi_dma_bresp != 0 || m_axi_dma_bid != 0) begin
              axi_error <= 1;
              commit_pending <= 0;
              state <= FAILED;
            end else if (write_cq) state <= from_sq ? COMPLETE : ACK_REQ;
            else if (last_burst) state <= RELEASE_REQ;
            else begin
              address_offset[10:7] <= next_burst;
              burst_len <= next_len;
              beat <= 0;
              state <= WRITE_NEXT;
            end
          end
          WRITE_NEXT: state <= WRITE_ADDR;
          RELEASE_REQ:
          if (transport_request && transport_ready) begin
            commit_pending <= 1;
            state <= RELEASE_WAIT;
          end
          RELEASE_WAIT:
          if (transport_done) begin
            if (transport_code != 0) begin
              axi_error <= 1;
              commit_pending <= 0;
              state <= FAILED;
            end else state <= CQ_START;
          end
          ACK_REQ: if (transport_request && transport_ready) state <= ACK_WAIT;
          ACK_WAIT:
          if (transport_done) begin
            if (transport_code != 0) begin
              axi_error <= 1;
              commit_pending <= 0;
              state <= FAILED;
            end else state <= COMPLETE;
          end
          COMPLETE: begin
            commit_pending   <= 0;
            cq_written_count <= cq_written_count + 1'b1;
            if (from_sq) sq_completed_count <= sq_completed_count + 1'b1;
            if (rx_valid) rx_head <= rx_head + 1'b1;
            state <= IDLE;
          end
          FAILED: ;
          default: state <= FAILED;
        endcase
    end
  end
endmodule
