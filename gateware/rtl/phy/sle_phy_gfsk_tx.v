// SPDX-License-Identifier: AGPL-3.0-only
// FT1 Gaussian FSK: BT=.5, modulation index=.5, signed IQ peak 8000.
// MULTIRATE profiles use 4 MS/s for 1M and 16 MS/s for 2M/4M.
// See verification/fpga/phy/gfsk_tx/CONTRACT.md for sampling and ROM layout.
module sle_phy_gfsk_tx #(
    parameter integer MAX_BITS = 4096,
    parameter integer COUNT_WIDTH = $clog2(MAX_BITS + 1),
    parameter integer MULTIRATE = 0,
    parameter integer SAMPLE_WIDTH = $clog2(
        MULTIRATE ? 8 * (MAX_BITS + 20) + 33 : 4 * (MAX_BITS + 10) + 17
    ),
    // Optional sealed-bit XOR applied while reading (reply variant).
    // FLIP_BIT<0 disables it. CRC_MASK bit 11 maps to bit index CRC_BASE.
    parameter integer FLIP_BIT = -1,
    parameter integer CRC_BASE = 0,
    parameter [11:0] CRC_MASK = 12'h000,
    // Two sealed bit stores share the phase/filter/ROM datapath. Loading and
    // generation remain serialized; start_bank selects an already loaded frame.
    parameter integer DUAL_BANK = 0
) (
    input wire clk,
    input wire rst,
    input wire cancel,
    input wire abort_run,
    input wire cfg_load,
    input wire cfg_bank,
    input wire [COUNT_WIDTH-1:0] cfg_bit_count,
    input wire start,
    input wire start_bank,
    input wire [1:0] start_rate,
    input wire start_flip,
    input wire s_valid,
    output wire s_ready,
    input wire s_bit,
    output reg loaded,
    output reg busy,
    output wire m_valid,
    input wire m_ready,
    output reg signed [15:0] m_i,
    output reg signed [15:0] m_q,
    output reg m_last,
    output wire [SAMPLE_WIDTH-1:0] m_index,
    output reg [31:0] reject_count,
    output reg [31:0] write_reject_count
);
  localparam [3:0] IDLE = 0,
        RISE_REQ = 1, RISE_MAKE = 2, DP_REQ = 3, DP_ACC = 4, TRIG_REQ = 5, BODY_MAKE = 6,
        ADV_REQ = 7, ADV_GET = 8, TAIL_REQ = 9, TAIL_MUL = 10, TAIL_MAKE = 11, HOLD = 12;
  localparam [1:0] RISE = 0, BODY = 1, TAIL = 2;
  // A maximum FT1 frame spills only 88 bits beyond a 16K bank. Keep
  // small overflows in LUTRAM instead of doubling both BRAM banks.
  localparam integer MAIN_BITS = MAX_BITS > 16384 && MAX_BITS <= 16640 ? 16384 : MAX_BITS;
  localparam integer RAM_ADDR_WIDTH = MAIN_BITS > 1 ? $clog2(MAIN_BITS) : 1;
  localparam integer STORE_ADDR_WIDTH = RAM_ADDR_WIDTH + (DUAL_BANK ? 1 : 0);
  localparam integer STORE_BITS = DUAL_BANK ? (2 << RAM_ADDR_WIDTH) : MAIN_BITS;
  // Include preamble and the b+3 lookahead even near a power-of-two edge.
  localparam integer SYMBOL_WIDTH = $clog2(MAX_BITS + (MULTIRATE ? 44 : 14));
  reg [3:0] state;
  reg [1:0] section;
  reg loading, pending;
  reg [COUNT_WIDTH-1:0] bit_count, write_count;
  reg load_bank_r, run_bank_r;
  reg [1:0] bank_loaded;
  reg [COUNT_WIDTH-1:0] bank_count[0:1];
  wire selected_bank = DUAL_BANK ? start_bank : 1'b0;
  wire start_loaded = DUAL_BANK ? bank_loaded[selected_bank] : loaded;
  reg [SYMBOL_WIDTH-1:0] total_symbols, symbol_index;
  reg [SAMPLE_WIDTH-1:0] sample_index;
  reg [3:0] ramp_index;
  reg [2:0] subsample;
  reg [1:0] rate;
  wire [1:0] requested_rate = MULTIRATE ? start_rate : 2'd0;
  wire rate_valid = requested_rate != 3;
  wire eight_sps = MULTIRATE && rate == 1;
  wire [2:0] last_subsample = eight_sps ? 7 : 3;
  wire [3:0] last_ramp = eight_sps ? 15 : 7;
  reg [1:0] bank_first_bit;
  reg preamble_first;
  reg [5:0] preamble_symbols;
  wire [5:0] requested_preamble = requested_rate == 2 ? 40 : requested_rate == 1 ? 20 : 10;
  wire requested_first = requested_rate != 0 && bank_first_bit[selected_bank];
  reg [1:0] older_symbol, previous_symbol, center, p1, p2;
  reg [31:0] phase;
  reg signed [15:0] last_i, last_q;
  reg signed [32:0] product_i, product_q;

  (* ram_style = "block" *) reg bit_ram[0:STORE_BITS-1];
  reg main_q, flip_q, flip_run;
  wire bit_q;
  (* rom_style = "block" *) reg [31:0] dphase_rom[0:1023];
  // Quarter-wave 0..pi/2 table (4096 x 16 = 2 RAMB36 instead of 8). Because
  // entry 4095 equals the +8000 quarter-turn peak at entry 4096, odd quadrants
  // map offset 0 to 4095 and nonzero offsets to 4096-off with zero LSB error.
  (* rom_style = "block" *) reg signed [15:0] sine_rom[0:4095];
  reg [15:0] envelope_rom[0:47];
  reg [31:0] dphase_q;
  reg signed [15:0] sine_q, cosine_q;
  reg sine_neg_q, cosine_neg_q;
  reg [15:0] envelope_q;
  initial begin : load_roms
    $readmemh("gfsk_dphase.mem", dphase_rom);
    $readmemh("gfsk_sine.mem", sine_rom);
    $readmemh("gfsk_envelope.mem", envelope_rom);
  end

  assign s_ready = loading && !loaded && !busy && !(rst || cancel || cfg_load || start);
  wire write_bit = s_valid && s_ready;
  wire run_abort = DUAL_BANK && abort_run;
  assign m_valid = pending && !(rst || cancel || run_abort);
  assign m_index = sample_index;
  wire cfg_bad = cfg_bit_count == 0 || cfg_bit_count > MAX_BITS;
  wire reject = cfg_load ? (busy || cfg_bad) : (start && (busy || !start_loaded || run_abort || !rate_valid));
  wire run = busy && !(rst || cancel || run_abort);

  // Only burst edges contain zero NRZ padding. The five possible window
  // shapes have 32 + 16 + 16 + 8 + 8 entries. Both sample rates therefore
  // fit in one 1024-word phase ROM, including the two padded end symbols.
  wire [4:0] window_bits = {older_symbol[1], previous_symbol[1], center[1], p1[1], p2[1]};
  wire [6:0] window_code = previous_symbol == 0 ? {4'b1000, window_bits[2:0]} :
                           p1 == 0 ? {4'b1001, window_bits[4:2]} :
                           older_symbol == 0 ? {3'b010, window_bits[3:0]} :
                           p2 == 0 ? {3'b011, window_bits[4:1]} : {2'b00, window_bits};
  // The next interior subsample can issue its synchronous lookup on the
  // current output handshake. ADV_REQ/GET still own the window at boundaries.
  wire next_lookup = MULTIRATE && rate != 0 && state == HOLD && section == BODY &&
                     subsample != last_subsample;
  wire [2:0] lookup_subsample = next_lookup ? subsample + 1'b1 : subsample;
  wire [9:0] dphase_addr = eight_sps ? {window_code, lookup_subsample} :
                           10'd640 + {window_code, lookup_subsample[1:0]};
  wire [SYMBOL_WIDTH-1:0] future_symbol = symbol_index + 3;
  wire [SYMBOL_WIDTH-1:0] future_bit = future_symbol - preamble_symbols;
  wire future_is_ram = future_symbol >= preamble_symbols && future_symbol < total_symbols;
  // Unsigned modulo phase. Round to closest 14-bit phase address, wrapping
  // at one turn; the positive half-cell tie goes to the next address.
  wire [31:0] rounded_phase = phase + 32'h00020000;
  wire [13:0] sine_addr = rounded_phase[31:18];
  wire [1:0] sine_quad = sine_addr[13:12];
  wire [1:0] cosine_quad = sine_quad + 2'd1;
  wire [11:0] trig_off = sine_addr[11:0];
  wire [11:0] trig_mirror = trig_off == 12'd0 ? 12'd4095 : (12'd0 - trig_off);
  wire [11:0] sine_qaddr = sine_quad[0] ? trig_mirror : trig_off;
  wire [11:0] cosine_qaddr = cosine_quad[0] ? trig_mirror : trig_off;
  wire signed [15:0] sine_val = sine_neg_q ? -sine_q : sine_q;
  wire signed [15:0] cosine_val = cosine_neg_q ? -cosine_q : cosine_q;
  wire [5:0] envelope_addr = eight_sps ?
                             (6'd16 + {section == TAIL, ramp_index}) :
                             {2'b0, section == TAIL, ramp_index[2:0]};
  wire [STORE_ADDR_WIDTH-1:0] write_addr = {load_bank_r, write_count[RAM_ADDR_WIDTH-1:0]};
  wire [STORE_ADDR_WIDTH-1:0] read_addr = {run_bank_r, future_bit[RAM_ADDR_WIDTH-1:0]};

  wire read_bit = run && state == ADV_REQ && future_is_ram;
  // Register both paths and their select together for ADV_GET.
  if (MAX_BITS > MAIN_BITS) begin : tail_store
    localparam integer TAIL_WIDTH = $clog2(MAX_BITS - MAIN_BITS > 1 ? MAX_BITS - MAIN_BITS : 2);
    localparam integer TAIL_DEPTH = (DUAL_BANK ? 2 : 1) << TAIL_WIDTH;
    (* ram_style = "distributed" *) reg tail_ram[0:TAIL_DEPTH-1];
    reg tail_q, select_tail;
    always @(posedge clk) begin
      if (write_bit && write_count[RAM_ADDR_WIDTH])
        tail_ram[{load_bank_r, write_count[TAIL_WIDTH-1:0]}] <= s_bit;
      if (read_bit) begin
        select_tail <= future_bit[RAM_ADDR_WIDTH];
        tail_q <= tail_ram[{run_bank_r, future_bit[TAIL_WIDTH-1:0]}];
      end
    end
    assign bit_q = select_tail ? tail_q : main_q;
  end else assign bit_q = main_q;

  // Independent synchronous memory ports; no data-array reset or clear.
  always @(posedge clk) begin
    if (write_bit && write_count < MAIN_BITS) bit_ram[write_addr] <= s_bit;
    if (read_bit) main_q <= bit_ram[read_addr];
    // Separate register keeps the BRAM read port free of logic.
    if (read_bit)
      flip_q <= flip_run && FLIP_BIT >= 0 &&
                (future_bit == FLIP_BIT || (future_bit >= CRC_BASE && future_bit < CRC_BASE + 12 &&
                                            CRC_MASK[CRC_BASE+11-future_bit]));
    if (run && (state == DP_REQ || next_lookup)) dphase_q <= dphase_rom[dphase_addr];
    if (run && state == TRIG_REQ) begin
      sine_q       <= sine_rom[sine_qaddr];
      cosine_q     <= sine_rom[cosine_qaddr];
      sine_neg_q   <= sine_quad[1];
      cosine_neg_q <= cosine_quad[1];
    end
    if (run && (state == RISE_REQ || state == TAIL_REQ)) envelope_q <= envelope_rom[envelope_addr];
  end

  function signed [15:0] round_q15;
    input signed [32:0] product;
    reg signed [33:0] adjusted;
    begin
      // Arithmetic shift floors; adding 16383 on the negative side
      // implements nearest with exact half ties away from zero.
      adjusted  = $signed({product[32], product}) + (product < 0 ? 34'sd16383 : 34'sd16384);
      round_q15 = adjusted >>> 15;
    end
  endfunction

  always @(posedge clk) begin
    if (rst) begin
      reject_count <= 0;
      write_reject_count <= 0;
    end else if (!cancel) begin
      if (reject && reject_count != 32'hffffffff) reject_count <= reject_count + 1'b1;
      if (s_valid && !s_ready && write_reject_count != 32'hffffffff)
        write_reject_count <= write_reject_count + 1'b1;
    end
    if (rst || cancel) begin
      flip_run <= 0;
      bank_first_bit <= 0;
      rate <= 0;
      preamble_symbols <= 10;
      preamble_first <= 0;
      loading <= 0;
      loaded <= 0;
      load_bank_r <= 0;
      run_bank_r <= 0;
      bank_loaded <= 0;
      bank_count[0] <= 0;
      bank_count[1] <= 0;
      busy <= 0;
      pending <= 0;
      state <= IDLE;
      section <= RISE;
      bit_count <= 0;
      write_count <= 0;
      total_symbols <= 0;
      symbol_index <= 0;
      sample_index <= 0;
      ramp_index <= 0;
      subsample <= 0;
      older_symbol <= 0;
      previous_symbol <= 0;
      center <= 0;
      p1 <= 0;
      p2 <= 0;
      phase <= 0;
      last_i <= 0;
      last_q <= 0;
      product_i <= 0;
      product_q <= 0;
      m_i <= 0;
      m_q <= 0;
      m_last <= 0;
    end else if (run_abort && busy) begin
      busy <= 0;
      pending <= 0;
      state <= IDLE;
    end else begin
      if (cfg_load && !busy && !cfg_bad) begin
        bit_count <= cfg_bit_count;
        load_bank_r <= DUAL_BANK ? cfg_bank : 1'b0;
        bank_count[DUAL_BANK ? cfg_bank : 1'b0] <= cfg_bit_count;
        bank_loaded[DUAL_BANK ? cfg_bank : 1'b0] <= 0;
        write_count <= 0;
        loading <= 1;
        loaded <= 0;
      end else if (!cfg_load && start && !busy && start_loaded && !run_abort && rate_valid) begin
        busy <= 1;
        run_bank_r <= selected_bank;
        rate <= requested_rate;
        preamble_symbols <= requested_preamble;
        preamble_first <= requested_first;
        total_symbols <= bank_count[selected_bank] + requested_preamble;
        flip_run <= start_flip;
        pending <= 0;
        state <= RISE_REQ;
        section <= RISE;
        sample_index <= 0;
        ramp_index <= 0;
        symbol_index <= 0;
        subsample <= 0;
        phase <= 0;
        // Two padding symbols followed by the first three alternating preamble symbols.
        older_symbol <= 0;
        previous_symbol <= 0;
        center <= requested_first ? 2 : 1;
        p1 <= requested_first ? 1 : 2;
        p2 <= requested_first ? 2 : 1;
        m_last <= 0;
      end
      if (write_bit) begin
        if (MULTIRATE && write_count == 0) bank_first_bit[load_bank_r] <= s_bit;
        write_count <= write_count + 1'b1;
        if (write_count + 1'b1 == bit_count) begin
          loaded <= 1;
          bank_loaded[load_bank_r] <= 1;
          loading <= 0;
        end
      end
      // Invalid requests during busy do not stall a valid handshake
      // or perturb the phase/window/output transaction.
      if (busy) begin
        case (state)
          RISE_REQ: state <= RISE_MAKE;
          RISE_MAKE: begin
            m_i <= $signed(envelope_q);
            m_q <= 0;
            m_last <= 0;
            pending <= 1;
            state <= HOLD;
          end
          DP_REQ:   state <= DP_ACC;
          DP_ACC: begin
            phase <= phase + dphase_q;
            state <= TRIG_REQ;
          end
          TRIG_REQ: state <= BODY_MAKE;
          BODY_MAKE: begin
            m_i <= cosine_val;
            m_q <= sine_val;
            last_i <= cosine_val;
            last_q <= sine_val;
            m_last <= 0;
            pending <= 1;
            state <= HOLD;
          end
          ADV_REQ: begin
            older_symbol <= previous_symbol;
            previous_symbol <= center;
            center <= p1;
            p1 <= p2;
            symbol_index <= symbol_index + 1'b1;
            subsample <= 0;
            if (future_is_ram) state <= ADV_GET;
            else begin
              if (future_symbol < preamble_symbols)
                p2 <= (future_symbol[0] ^ preamble_first) ? 2'd2 : 2'd1;
              else p2 <= 0;
              state <= DP_REQ;
            end
          end
          ADV_GET: begin
            p2 <= (bit_q ^ flip_q) ? 2'd2 : 2'd1;
            state <= DP_REQ;
          end
          TAIL_REQ: state <= TAIL_MUL;
          TAIL_MUL: begin
            // Factor includes +32768, hence signed 17-bit operand.
            // Signed 16x17 -> signed 33-bit products, no truncation.
            product_i <= last_i * $signed({1'b0, envelope_q});
            product_q <= last_q * $signed({1'b0, envelope_q});
            state <= TAIL_MAKE;
          end
          TAIL_MAKE: begin
            m_i <= round_q15(product_i);
            m_q <= round_q15(product_q);
            m_last <= ramp_index == last_ramp;
            pending <= 1;
            state <= HOLD;
          end
          HOLD:
          if (m_ready) begin
            pending <= 0;
            sample_index <= sample_index + 1'b1;
            case (section)
              RISE:
              if (ramp_index == last_ramp) begin
                section <= BODY;
                state   <= DP_REQ;
              end else begin
                ramp_index <= ramp_index + 1'b1;
                state <= RISE_REQ;
              end
              BODY:
              if (subsample != last_subsample) begin
                subsample <= subsample + 1'b1;
                state <= next_lookup ? DP_ACC : DP_REQ;
              end else if (symbol_index + 1'b1 == total_symbols) begin
                section <= TAIL;
                ramp_index <= 0;
                state <= TAIL_REQ;
              end else state <= ADV_REQ;
              TAIL:
              if (ramp_index == last_ramp) begin
                state <= IDLE;
                busy  <= 0;
              end else begin
                ramp_index <= ramp_index + 1'b1;
                state <= TAIL_REQ;
              end
              default: state <= IDLE;
            endcase
          end
          default:  state <= IDLE;
        endcase
      end
    end
  end
endmodule
