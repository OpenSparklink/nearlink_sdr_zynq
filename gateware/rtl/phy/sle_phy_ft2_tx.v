// SPDX-License-Identifier: AGPL-3.0-only
// FT2 QPSK 3/4 connection frames. Seal symbols in two banks;
// FIRE selects an immutable candidate and its NESN variant for the shared RRC.
module sle_phy_ft2_tx #(
    parameter integer LONG_4M = 0,
    // Integrated hopping mode supplies the EVENT seed at FIRE.
    parameter integer SEED_ON_FIRE = 0
) (
    input wire clk,
    rst,
    cancel,
    abort_run,
    retain_prepared,
    input wire load_begin,
    load_bank,
    load_connect,
    load_factory,
    load_pilot4,
    load_crc32,
    input wire [1:0] rate,
    input wire [10:0] load_length,
    input wire [23:0] load_lid,
    load_crc_init,
    input wire [6:0] load_white_seed,
    input wire [19:0] load_info,
    output wire load_ready,
    input wire s_valid,
    output wire s_ready,
    input wire [7:0] s_byte,
    output wire loaded,
    prepare_ready,
    input wire prepare,
    fire,
    fire_bank,
    fire_flip,
    output wire [1:0] prepared_banks,
    output wire fire_ready,
    busy,
    output reg config_reject,
    output wire [16:0] load_samples,
    output wire m_valid,
    input wire m_ready,
    output wire signed [15:0] m_i,
    m_q,
    output wire m_last
);
  localparam IDLE=0, PREFIX=1, HEAD_CRC=2, PRIME=3, PLACE=4, BUTTERFLY=5,
             EMIT=6, PILOT=7, NEXT_BLOCK=8, SEAL=9, RUN=10;
  reg [3:0] state;
  reg [1:0] sealed;
  reg descriptor, bank, run_bank;
  localparam BYTE_BITS   = LONG_4M ? 11 : 8;
  localparam SYMBOL_BITS = LONG_4M ? 14 : 11;
  localparam BLOCK_BITS  = LONG_4M ? 5 : 1;
  reg [BYTE_BITS-1:0] length, written;
  reg [27:0] header;
  reg pilot4;
  reg [11:0] crc12;
  reg [23:0] crc24;
  reg [6:0] bank_seed[0:1];
  reg [4:0] head_index;
  reg [SYMBOL_BITS-1:0] symbol_count, bank_symbols[0:1];
  reg [7:0] bytes[0:(1<<BYTE_BITS)-1];
  wire stop = rst || cancel;
  wire valid_config = load_connect && !load_factory && !load_crc32 &&
                      (load_length<=255 || (LONG_4M && rate==2)) &&
                      load_info[19:9]==load_length && load_info[2]==(load_length==0);
  assign load_ready = !stop && state == IDLE;
  wire load = load_begin && load_ready;
  wire sync_valid;
  wire [63:0] sync_word;
  sle_phy_ft2_sync sync (
      .clk  (clk),
      .rst  (stop),
      .load (load),
      .lid  (load_lid),
      .valid(sync_valid),
      .word (sync_word)
  );
  // A full Polar(1024,768) block consumes 96 bytes. Remove only enough
  // leading blocks to put the rest in the shared 160..255 byte layout.
  // 96 is three 32-byte groups. Both lookups depend on only six input
  // bits and the low five length bits pass through unchanged.
  wire extended = LONG_4M && load_length > 255;
  wire [5:0] groups = load_length[10:5] - 6'd5;
  wire [4:0] leading = extended ? groups / 3 : 0;
  wire [2:0] tail_groups = extended ? 5 + groups % 3 : load_length[7:5];
  wire [7:0] tail_length = {tail_groups, load_length[4:0]};
  wire tail1024;
  wire [BLOCK_BITS-1:0] n1024 = leading + tail1024;
  wire [1:0] n512, n256, n128, n64;
  wire [11:0] coded_bits;
  sle_phy_ft2_layout layout (
      .length(tail_length),
      .n1024(tail1024),
      .n512(n512),
      .n256(n256),
      .n128(n128),
      .n64(n64),
      .coded_bits(coded_bits)
  );
  // Every code length is a multiple of 32. Include both control pilots
  // only when a body follows; the last body group has no trailing pilot.
  reg [6:0] tail_coded_groups;
  reg [4:0] load_leading;
  wire [SYMBOL_BITS-5:0] load_coded_groups = {load_leading, 5'b0} + tail_coded_groups;
  reg [1:0] load_rate;
  always @(posedge clk)
    if (load) begin
      tail_coded_groups <= coded_bits[11:5];
      load_leading <= leading;
      load_rate <= rate;
    end
  wire [5:0] preamble_symbols = rate == 2 ? 40 : rate == 1 ? 20 : 10;
  wire [5:0] load_preamble = load_rate == 2 ? 40 : load_rate == 1 ? 20 : 10;
  wire [SYMBOL_BITS-1:0] load_symbols = 11'd65 + load_preamble + {load_coded_groups, 4'b0} +
      (pilot4 ? {2'd0, load_coded_groups, 2'b0} : {4'd0, load_coded_groups});
  // 20-symbol RRC span; the first and last symbols are 1 SPS apart.
  wire [16:0] shaped_span = load_symbols + 17'd19;
  assign load_samples = (load_rate == 2 ? shaped_span << 2 :
                         load_rate == 1 ? shaped_span << 3 :
                         shaped_span << 4) + 1'b1;
  assign s_ready = !stop && state == IDLE && descriptor && written < length && !load_begin;
  assign loaded=!stop && state==IDLE && descriptor && sync_valid && written==length && !load_begin;
  assign prepare_ready = loaded;
  assign prepared_banks = stop ? 2'b00 : sealed;
  assign fire_ready = load_ready && !load_begin && !prepare && !abort_run && sealed[fire_bank];
  assign busy = state != IDLE;

  function [23:0] crc_byte(input [23:0] init, input [7:0] value);
    integer i;
    reg [23:0] c;
    begin
      c = init;
      for (i = 0; i < 8; i = i + 1) c = {c[22:0], 1'b0} ^ ({24{c[23] ^ value[i]}} & 24'h00065b);
      crc_byte = c;
    end
  endfunction
  function [7:0] polar_byte(input [7:0] u);
    reg [7:0] a, b;
    begin
      a = u ^ ((u >> 1) & 8'h55);
      b = a ^ ((a >> 2) & 8'h33);
      polar_byte = b ^ ((b >> 4) & 8'h0f);
    end
  endfunction

  reg is_head;
  reg [BLOCK_BITS-1:0] left1024;
  reg [1:0] left512, left256, left128;
  reg [10:0] n, k;
  reg [9:0] pos;
  reg [BYTE_BITS+3:0] info_pos;
  wire [BYTE_BITS+3:0] body_start_crc = {1'b0, length, 3'b0};
  wire [BYTE_BITS+3:0] body_end = body_start_crc + 24;
  wire [BYTE_BITS+3:0] remaining = body_end - info_pos;
  wire [7:0] payload_byte;
  // CRC bits follow payload MSB first. For a non-power-of-two width,
  // use the displacement from this frame's actual CRC origin.
  wire [4:0] crc_bit_offset = info_pos - body_start_crc;
  wire info_bit=is_head ? (info_pos<28 ? header[info_pos[4:0]] : crc12[39-info_pos]) :
                info_pos<body_start_crc ? payload_byte[info_pos[2:0]] : crc24[23-crc_bit_offset];
  wire [7:0] rank_address = n[10:3] + {1'b0, pos[9:3]} + (state == PLACE && (&pos[2:0]));
  wire [7:0] frozen;
  sle_phy_polar_rank #(
      .GENERAL_K(0)
  ) rank (
      .clk(clk),
      .address(rank_address),
      .n_words(n[10:3]),
      .k(k),
      .ranks(),
      .frozen(frozen)
  );
  wire information = !frozen[pos[2:0]];
  if (LONG_4M) begin : payload_ram
    // PRIME supplies the first byte. Only an information bit, never a
    // frozen bit, can cross a byte boundary on the following PLACE cycle.
    wire advance = state == PLACE && information && (&info_pos[2:0]);
    reg [7:0] data;
    always @(posedge clk)
      if (state == PRIME || state == PLACE)
        data <= bytes[info_pos[BYTE_BITS+2:3]+advance];
    assign payload_byte = data;
  end else begin : payload_lut
    assign payload_byte = bytes[info_pos[BYTE_BITS+2:3]];
  end
  reg [6:0] packed_bits;
  wire [7:0] filled_byte = polar_byte({information && info_bit, packed_bits});
  (* ram_style="distributed" *) reg [7:0] scratch[0:127];
  reg [6:0] word_pos, stride;
  wire [7:0] next_word = {1'b0, word_pos} + 1'b1;
  wire [7:0] upper_word = {1'b0, word_pos} + {1'b0, stride};
  // PLACE initializes each byte and BUTTERFLY updates its lower operand.
  // EMIT uses the same primary read address; only the upper operand needs
  // an independent read port.
  wire butterfly = state == BUTTERFLY;
  wire [6:0] scratch_address = butterfly ? word_pos : pos[9:3];
  wire [7:0] coded_byte = scratch[scratch_address];
  wire [7:0] updated_byte = coded_byte ^ scratch[upper_word[6:0]];
  wire [1:0] dibit = coded_byte[{pos[2:1], 1'b0}+:2];
  always @(posedge clk) begin
    if (s_valid && s_ready) bytes[written] <= s_byte;
    if (butterfly || (state == PLACE && (&pos[2:0])))
      scratch[scratch_address] <= butterfly ? updated_byte : filled_byte;
  end

  // Linear Polar(64,40) image of A2 NESN plus its CRC12 delta. The
  // whitened XOR delta is identical for every seed and header value.
  localparam [63:0] NESN_CODE_DELTA = 64'hc98dc98d36723672;
  wire [1:0] delta = NESN_CODE_DELTA[pos[5:0]+:2];
  wire [1:0] prefix_bits = sync_word[(symbol_count-preamble_symbols)*2+:2];
  wire [1:0] label=state==EMIT ? dibit :
                   state==PREFIX && symbol_count>=preamble_symbols ? prefix_bits : 2'b00;
  // Store the unwhitened octant MSBs and the whitening enable. The shaper
  // derives the alternating octant LSB from the absolute symbol index.
  (* ram_style="block" *) reg [2:0] symbols_mem[0:(2<<SYMBOL_BITS)-1];
  // The 32 header dibits span 33 addresses (one intervening pilot).
  // Their low six address bits are unique within each bank. Qualify the
  // lookup by the sealed header position and the coded flag to exclude
  // the pilot and every subsequent alias, even on long frames.
  (* ram_style="distributed" *) reg [1:0] header_delta[0:127];
  reg [6:0] header_start[0:1];
  wire [SYMBOL_BITS-1:0] read_address;
  wire read_bank = state == IDLE ? fire_bank : run_bank;
  wire [SYMBOL_BITS-1:0] header_offset = read_address - header_start[read_bank];
  reg [2:0] symbol_q;
  reg [1:0] delta_q;
  reg header_q;
  wire [4:0] symbol_word = {header_q && symbol_q[0] ? delta_q : 2'b00, symbol_q};
  // Both memories and the range check sample address zero on FIRE.
  always @(posedge clk) begin
    if (state == PREFIX || state == EMIT || state == PILOT)
      symbols_mem[{bank, symbol_count}] <= {label[0], ^label, state == EMIT};
    if (state == HEAD_CRC) header_start[bank] <= symbol_count[6:0];
    if (state == EMIT && is_head) header_delta[{bank, symbol_count[5:0]}] <= {delta[0], ^delta};
    symbol_q <= symbols_mem[{read_bank, read_address}];
    delta_q  <= header_delta[{read_bank, read_address[5:0]}];
    header_q <= header_offset < 33;
  end
  wire start = fire && fire_ready;
  sle_phy_ft2_shape #(
      .SYMBOL_BITS(SYMBOL_BITS)
  ) shape (
      .clk(clk),
      .rst(stop || (state == RUN && abort_run)),
      .start(start),
      .white_seed(SEED_ON_FIRE ? load_white_seed : bank_seed[fire_bank]),
      .rate(rate),
      .symbols(bank_symbols[fire_bank]),
      .address(read_address),
      .symbol_word(symbol_word),
      .flip(fire_flip),
      .m_valid(m_valid),
      .m_ready(m_ready),
      .m_i(m_i),
      .m_q(m_q),
      .m_last(m_last)
  );
  reg  end_block;
  wire last_pair = pos + 11'd2 == n;
  always @(posedge clk) begin
    config_reject <= !stop && load && !valid_config;
    if (stop) begin
      state <= IDLE;
      descriptor <= 0;
      sealed <= 0;
      config_reject <= 0;
    end else begin
      case (state)
        IDLE: begin
          if (load) begin
            descriptor <= valid_config;
            sealed[load_bank] <= 0;
            bank <= load_bank;
            length <= load_length[BYTE_BITS-1:0];
            pilot4 <= load_pilot4;
            header <= {load_info, 8'h06};
            written <= 0;
            bank_seed[load_bank] <= load_white_seed;
            crc24 <= load_crc_init;
            left1024 <= n1024;
            left512 <= n512;
            left256 <= n256;
            left128 <= n128;
          end else if (s_ready && s_valid) begin
            written <= written + 1'b1;
            crc24   <= crc_byte(crc24, s_byte);
          end else if (prepare && prepare_ready) begin
            descriptor <= 0;
            symbol_count <= 0;
            crc12 <= sync_word[11:0];
            head_index <= 0;
            state <= PREFIX;
          end else if (start) begin
            run_bank <= fire_bank;
            state <= RUN;
          end
        end
        PREFIX: begin
          symbol_count <= symbol_count + 1'b1;
          if (symbol_count == preamble_symbols + 31) state <= HEAD_CRC;
        end
        HEAD_CRC: begin
          crc12 <= {crc12[10:0], 1'b0} ^ ({12{crc12[11] ^ header[head_index]}} & 12'h80f);
          head_index <= head_index + 1'b1;
          if (head_index == 27) begin
            n <= 64;
            k <= 11'd40;
            info_pos <= 0;
            is_head <= 1;
            pos <= 0;
            state <= PRIME;
          end
        end
        PRIME:   state <= PLACE;  // synchronous frozen-mask ROM
        PLACE: begin
          packed_bits <= {information && info_bit, packed_bits[6:1]};
          if (information) info_pos <= info_pos + 1'b1;
          pos <= pos + 1'b1;
          if (pos + 11'd1 == n) begin
            stride <= 1;
            word_pos <= 0;
            pos <= 0;
            state <= BUTTERFLY;
          end
        end
        BUTTERFLY: begin
          if (upper_word + 1'b1 == n[10:3]) begin
            if ({stride, 1'b0} == n[10:3]) state <= EMIT;
            stride   <= stride << 1;
            word_pos <= 0;
          end else word_pos <= (next_word[6:0] & stride) != 0 ? next_word + stride : next_word;
        end
        EMIT: begin
          pos <= pos + 2'd2;
          symbol_count <= symbol_count + 1'b1;
          end_block <= last_pair;
          if (last_pair && (is_head ? length == 0 : info_pos == body_end)) state <= SEAL;
          else if (!is_head && pilot4 ? pos[2:0] == 6 : pos[4:0] == 30) state <= PILOT;
        end
        PILOT: begin
          symbol_count <= symbol_count + 1'b1;
          state <= end_block ? NEXT_BLOCK : EMIT;
          if (end_block && is_head) info_pos <= 0;
        end
        NEXT_BLOCK: begin
          is_head <= 0;
          pos <= 0;
          state <= PRIME;
          if (left1024 != 0) begin
            n <= 1024;
            k <= 768;
            left1024 <= left1024 - 1'b1;
          end else if (left512 != 0) begin
            n <= 512;
            k <= 382;
            left512 <= left512 - 1'b1;
          end else if (left256 != 0) begin
            n <= 256;
            k <= 189;
            left256 <= left256 - 1'b1;
          end else if (left128 != 0) begin
            n <= 128;
            k <= 90;
            left128 <= left128 - 1'b1;
          end else begin
            n <= 64;
            k <= remaining < 45 ? remaining[10:0] : 11'd45;
          end
        end
        SEAL: begin
          bank_symbols[bank] <= symbol_count;
          sealed[bank] <= 1;
          state <= IDLE;
        end
        RUN:
        if (abort_run || (m_valid && m_ready && m_last)) begin
          state <= IDLE;
          if (!retain_prepared) sealed[run_bank] <= 0;
        end
        default: state <= IDLE;
      endcase
    end
  end
endmodule
