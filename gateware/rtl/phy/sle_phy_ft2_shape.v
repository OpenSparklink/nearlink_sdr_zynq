// SPDX-License-Identifier: AGPL-3.0-only
// Fixed 16 MS/s DAC, beta=.4 RRC. Four phases are accumulated in parallel;
// each lane processes two pulse taps per clock to sustain 4 Msym/s.
module sle_phy_ft2_shape #(
    parameter integer SYMBOL_BITS = 11
) (
    input wire clk,
    rst,
    start,
    input wire [6:0] white_seed,
    input wire [1:0] rate,
    input wire [SYMBOL_BITS-1:0] symbols,
    output wire [SYMBOL_BITS-1:0] address,
    // [4:3] NESN delta, [2:1] unwhitened octant MSBs, [0] coded dibit.
    input wire [4:0] symbol_word,
    input wire flip,
    output wire m_valid,
    input wire m_ready,
    output wire signed [15:0] m_i,
    m_q,
    output wire m_last
);
  localparam IDLE = 0, INSERT = 1, SUM = 2, PUBLISH = 3;
  reg [1:0] state, subgroup, phase, last_subgroup;
  reg [SYMBOL_BITS-1:0] group_index, frame_symbols;
  reg [3:0] pair_index;
  reg [2:0] table_base;
  reg use_flip;
  reg [3:0] history[0:20];
  assign address = state == IDLE ? 0 : state == INSERT ? group_index : group_index + 1'b1;
  reg [6:0] white;
  function [6:0] white_next(input [6:0] s);
    white_next = {s[5:0], 1'b0} ^ ({7{s[6]}} & 7'h11);
  endfunction
  wire [6:0] white_1 = white_next(white);
  wire [1:0] mask = symbol_word[0] ? {white[6], white[6] ^ white_1[6]} : 2'b00;
  wire [1:0] label = symbol_word[2:1] ^ mask ^ (symbol_word[4:3] & {2{use_flip}});
  wire [2:0] octant = {label, !group_index[0]};
  wire [2:0] segment = table_base + subgroup;
  // Each constant row stores a group of four RRC phases, signed Q15,
  // paired with the corresponding diagonal (1/sqrt(2)) contributions.
  function [127:0] coefficients(input integer segment_id, input integer delay);
    case (segment_id * 21 + delay)
      0: coefficients = 128'h001d002800100017fff6fff1ffe9ffdf;
      1: coefficients = 128'hfffafff8ffe2ffd6ffecffe4000b000f;
      2: coefficients = 128'hffd5ffc4fffdfffb0020002d001c0027;
      3: coefficients = 128'h002e00420036004c0007000affd7ffc6;
      4: coefficients = 128'h002b003dffdaffcaffc2ffa8fff2ffed;
      5: coefficients = 128'hff6cff2fffafff8d0029003a005e0084;
      6: coefficients = 128'h002a003c00ae00f60063008cffbcffa0;
      7: coefficients = 128'h0232031a0062008bff23fec7ff48fefc;
      8: coefficients = 128'hf7daf47afac5f89bffa9ff85027a0380;
      9: coefficients = 128'h2b993da81b1d2658089f0c32fbc9fa09;
      10: coefficients = 128'h089f0c321b1d26582b993da8323446ff;
      11: coefficients = 128'hffa9ff85fac5f89bf7daf47afbc9fa09;
      12: coefficients = 128'hff23fec70062008b0232031a027a0380;
      13: coefficients = 128'h0063008c00ae00f6002a003cff48fefc;
      14: coefficients = 128'h0029003affafff8dff6cff2fffbcffa0;
      15: coefficients = 128'hffc2ffa8ffdaffca002b003d005e0084;
      16: coefficients = 128'h0007000a0036004c002e0042fff2ffed;
      17: coefficients = 128'h0020002dfffdfffbffd5ffc4ffd7ffc6;
      18: coefficients = 128'hffecffe4ffe2ffd6fffafff8001c0027;
      19: coefficients = 128'hfff6fff100100017001d0028000b000f;
      20: coefficients = 128'h000000000000000000000000ffe9ffdf;
      21: coefficients = 128'h00020003fff9fff6fff2ffecfff0ffe9;
      22: coefficients = 128'hffebffe3fff2ffecfffcfffb0008000b;
      23: coefficients = 128'h000c001200160020001900230014001c;
      24: coefficients = 128'h0019002300050007fff1ffebffe3ffd7;
      25: coefficients = 128'hffd5ffc3ffd4ffc2ffe1ffd4fff6fff2;
      26: coefficients = 128'hfff3ffee001d0029003900510042005e;
      27: coefficients = 128'h0071009f00460063000b000fffd0ffbc;
      28: coefficients = 128'hffb7ff99ff64ff23ff54ff0dff7eff48;
      29: coefficients = 128'hfe14fd48ffc3ffa9010a017801c0027a;
      30: coefficients = 128'h0c6d11930619089f00d20129fd05fbc9;
      31: coefficients = 128'h199124281ed42b99224a307f237f3234;
      32: coefficients = 128'hfaddf8bdfa3df7dafadbf8b9fd05fbc9;
      33: coefficients = 128'h00f20156018d023201e202aa01c0027a;
      34: coefficients = 128'h005e0085001e002affcbffb5ff7eff48;
      35: coefficients = 128'hffa4ff7eff98ff6cffa7ff82ffd0ffbc;
      36: coefficients = 128'h00000000001e002b0037004e0042005e;
      37: coefficients = 128'h0029003b0021002e000e0014fff6fff2;
      38: coefficients = 128'hffeeffe6ffe2ffd5ffdeffcfffe3ffd7;
      39: coefficients = 128'hfff1ffebfffcfffa0009000c0014001c;
      40: coefficients = 128'h0012001a0014001d001000170008000b;
      41: coefficients = 128'h000000000000000000000000fff0ffe9;
      42: coefficients = 128'h001000170014001d0012001a000c0010;
      43: coefficients = 128'h0009000cfffcfffafff1ffebffebffe2;
      44: coefficients = 128'hffdeffcfffe2ffd5ffeeffe6fffefffd;
      45: coefficients = 128'h000e00140021002e0029003b00260036;
      46: coefficients = 128'h0037004e001e002b00000000ffe5ffda;
      47: coefficients = 128'hffa7ff82ff98ff6cffa4ff7effc7ffaf;
      48: coefficients = 128'hffcbffb5001e002a005e0085007b00ae;
      49: coefficients = 128'h01e202aa018d023200f2015600460062;
      50: coefficients = 128'hfadbf8b9fa3df7dafaddf8bdfc4efac5;
      51: coefficients = 128'h224a307f1ed42b9919912428132c1b1d;
      52: coefficients = 128'h00d201290619089f0c6d1193132c1b1d;
      53: coefficients = 128'h010a0178ffc3ffa9fe14fd48fc4efac5;
      54: coefficients = 128'hff54ff0dff64ff23ffb7ff9900460062;
      55: coefficients = 128'h000b000f004600630071009f007b00ae;
      56: coefficients = 128'h00390051001d0029fff3ffeeffc7ffaf;
      57: coefficients = 128'hffe1ffd4ffd4ffc2ffd5ffc3ffe5ffda;
      58: coefficients = 128'hfff1ffeb000500070019002300260036;
      59: coefficients = 128'h0019002300160020000c0012fffefffd;
      60: coefficients = 128'hfffcfffbfff2ffecffebffe3ffebffe2;
      61: coefficients = 128'hfff2ffecfff9fff600020003000c0010;
      62: coefficients = 128'h00000000000000000000000000000000;
      63: coefficients = 128'hfff8fff5fff6fff2fff5fff0fff4fff0;
      64: coefficients = 128'hfffafff7fffdfffc0001000200050008;
      65: coefficients = 128'h001100190012001900100017000e0014;
      66: coefficients = 128'hfffcfffbfff6fff1fff0ffe9ffecffe3;
      67: coefficients = 128'hffe4ffd9ffeaffe1fff1ffebfff9fff6;
      68: coefficients = 128'h0020002d00290039002e0040002f0042;
      69: coefficients = 128'h001d00290008000bfff2ffecffdeffd0;
      70: coefficients = 128'hff86ff53ff86ff54ff91ff63ffa4ff7e;
      71: coefficients = 128'h0054007700bc010a010a0178013d01c0;
      72: coefficients = 128'h0254034c009400d2ff18feb8fde4fd05;
      73: coefficients = 128'h173520d2183f224a18e32331191a237f;
      74: coefficients = 128'hfc04fa5efc5dfadbfcfbfbbbfde4fd05;
      75: coefficients = 128'h013f01c4015501e2015501e3013d01c0;
      76: coefficients = 128'hfff8fff5ffdaffcbffbdffa2ffa4ff7e;
      77: coefficients = 128'hffb9ff9bffc1ffa7ffcdffb9ffdeffd0;
      78: coefficients = 128'h001f002c00270037002d003f002f0042;
      79: coefficients = 128'h00110018000a000e00020002fff9fff6;
      80: coefficients = 128'hffe8ffdfffe8ffdeffe9ffdfffecffe3;
      81: coefficients = 128'h0002000200060009000a000f000e0014;
      82: coefficients = 128'h000d0013000c00100009000c00050008;
      83: coefficients = 128'h000000000000000000000000fff4fff0;
      84: coefficients = 128'h0005000700020002fffefffdfffbfff9;
      85: coefficients = 128'hfff1ffeafff1ffebfff3ffeefff6fff2;
      86: coefficients = 128'h000400050009000c000d001200100016;
      87: coefficients = 128'h0017002000110019000b000f00040005;
      88: coefficients = 128'hffe6ffdbffe2ffd5ffe0ffd3ffe1ffd4;
      89: coefficients = 128'hffe7ffdcfff7fff3000600090014001d;
      90: coefficients = 128'h0057007b005000710043005f00320046;
      91: coefficients = 128'hfffbfff8ffccffb7ffa9ff85ff91ff64;
      92: coefficients = 128'hfe01fd2dfea4fe14ff42fef4ffd5ffc3;
      93: coefficients = 128'h0b2b0fcb08ca0c6d067b092b04500619;
      94: coefficients = 128'h0fe216761214199114121c6215cd1ed4;
      95: coefficients = 128'hfcd4fb83fc5efaddfc0efa6cfbedfa3d;
      96: coefficients = 128'h006d009a00ab00f200e601450119018d;
      97: coefficients = 128'h005000720043005e002e00420015001e;
      98: coefficients = 128'hffcaffb3ffbfffa4ffb8ff9bffb6ff98;
      99: coefficients = 128'hfff6fff100000000000b000f0016001e;
      100: coefficients = 128'h001d0029001d0029001b002700170021;
      101: coefficients = 128'hfff9fff5fff3ffeeffeeffe7ffebffe2;
      102: coefficients = 128'hfff3ffedfff5fff1fff9fff6fffdfffc;
      103: coefficients = 128'h000b000f000d0012000e0014000e0014;
      104: coefficients = 128'h00000000000000000000000000000000;
      105: coefficients = 128'h000e0014000d0012000b000f0008000c;
      106: coefficients = 128'hfff9fff6fff5fff1fff3ffedfff1ffeb;
      107: coefficients = 128'hffeeffe7fff3ffeefff9fff5fffefffe;
      108: coefficients = 128'h001b0027001d0029001d0029001b0026;
      109: coefficients = 128'h000b000f00000000fff6fff1ffedffe5;
      110: coefficients = 128'hffb8ff9bffbfffa4ffcaffb3ffd7ffc7;
      111: coefficients = 128'h002e00420043005e005000720057007b;
      112: coefficients = 128'h00e6014500ab00f2006d009a00310046;
      113: coefficients = 128'hfc0efa6cfc5efaddfcd4fb83fd63fc4e;
      114: coefficients = 128'h14121c62121419910fe216760d8e132c;
      115: coefficients = 128'h067b092b08ca0c6d0b2b0fcb0d8e132c;
      116: coefficients = 128'hff42fef4fea4fe14fe01fd2dfd63fc4e;
      117: coefficients = 128'hffa9ff85ffccffb7fffbfff800310046;
      118: coefficients = 128'h0043005f005000710057007b0057007b;
      119: coefficients = 128'h00060009fff7fff3ffe7ffdcffd7ffc7;
      120: coefficients = 128'hffe0ffd3ffe2ffd5ffe6ffdbffedffe5;
      121: coefficients = 128'h000b000f0011001900170020001b0026;
      122: coefficients = 128'h000d00120009000c00040005fffefffe;
      123: coefficients = 128'hfff3ffeefff1ffebfff1ffeafff1ffeb;
      124: coefficients = 128'hfffefffd00020002000500070008000c;
      125: coefficients = 128'h00000000000000000000000000000000;
      126: coefficients = 128'h0009000c000c0010000d0013000e0014;
      127: coefficients = 128'h000a000f0006000900020002fffdfffc;
      128: coefficients = 128'hffe9ffdfffe8ffdeffe8ffdfffebffe2;
      129: coefficients = 128'h00020002000a000e0011001800170021;
      130: coefficients = 128'h002d003f00270037001f002c0016001e;
      131: coefficients = 128'hffcdffb9ffc1ffa7ffb9ff9bffb6ff98;
      132: coefficients = 128'hffbdffa2ffdaffcbfff8fff50015001e;
      133: coefficients = 128'h015501e3015501e2013f01c40119018d;
      134: coefficients = 128'hfcfbfbbbfc5dfadbfc04fa5efbedfa3d;
      135: coefficients = 128'h18e32331183f224a173520d215cd1ed4;
      136: coefficients = 128'hff18feb8009400d20254034c04500619;
      137: coefficients = 128'h010a017800bc010a00540077ffd5ffc3;
      138: coefficients = 128'hff91ff63ff86ff54ff86ff53ff91ff64;
      139: coefficients = 128'hfff2ffec0008000b001d002900320046;
      140: coefficients = 128'h002e0040002900390020002d0014001d;
      141: coefficients = 128'hfff1ffebffeaffe1ffe4ffd9ffe1ffd4;
      142: coefficients = 128'hfff0ffe9fff6fff1fffcfffb00040005;
      143: coefficients = 128'h00100017001200190011001900100016;
      144: coefficients = 128'h00010002fffdfffcfffafff7fff6fff2;
      145: coefficients = 128'hfff5fff0fff6fff2fff8fff5fffbfff9;
      146: coefficients = 128'h00000000000000000000000000000000;
      default: coefficients = 0;
    endcase
  endfunction
  reg first, first_pair, read_valid, pair_valid, output_valid, last_word;
  wire release_word = output_valid && m_ready && (phase == 3 || last_word);
  wire publish = state == PUBLISH && !read_valid && !pair_valid && (!output_valid || release_word);
  wire [63:0] output_i, output_q;
  genvar lane, side;
  for (lane = 0; lane < 4; lane = lane + 1) begin : phases
    wire signed [15:0] vi[0:1], vq[0:1];
    for (side = 0; side < 2; side = side + 1) begin : taps
      wire [4:0] index = {pair_index, 1'b0} + side;
      wire [3:0] symbol = index <= 20 ? history[index] : 4'd0;
      wire diagonal = symbol[0];
      wire negate_i = symbol[2] ^ (symbol[1] && diagonal);
      wire zero_i = !symbol[3] || (!diagonal && symbol[1]);
      wire zero_q = !symbol[3] || (!diagonal && !symbol[1]);
      wire [9:0] ai = zero_i ? 10'h200 : {1'b0, segment, negate_i, diagonal, pair_index};
      wire [9:0] aq = zero_q ? 10'h200 : {1'b0, segment, symbol[2], diagonal, pair_index};
      (* rom_style="block" *) reg signed [15:0] rom[0:1023];
      integer entry;
      reg [127:0] row;
      reg [15:0] value;
      initial begin
        for (entry = 0; entry < 1024; entry = entry + 1) begin
          row = coefficients((entry >> 6) & 7, 2 * (entry & 15) + side);
          value = entry[4] ? row[lane*32+16+:16] : row[lane*32+:16];
          rom[entry] = entry[9] ? 16'd0 : entry[5] ? -value : value;
        end
      end
      reg signed [15:0] a, b;
      always @(posedge clk) begin
        a <= rom[ai];
        b <= rom[aq];
      end
      assign vi[side] = a;
      assign vq[side] = b;
    end
    // Both sums are modulo 2**16. Zero the feedback operand on the
    // first pair so every accumulation uses the same adder.
    (* use_dsp = "yes" *) reg signed [15:0] pair_i, pair_q, acc_i, acc_q;
    reg signed [15:0] hold_i, hold_q;
    always @(posedge clk) begin
      pair_i <= vi[0] + vi[1];
      pair_q <= vq[0] + vq[1];
      if (pair_valid) begin
        acc_i <= pair_i + (first_pair ? 16'sd0 : acc_i);
        acc_q <= pair_q + (first_pair ? 16'sd0 : acc_q);
      end
      if (publish) begin
        hold_i <= acc_i;
        hold_q <= acc_q;
      end
    end
    assign output_i[lane*16+:16] = hold_i;
    assign output_q[lane*16+:16] = hold_q;
  end
  assign m_valid = output_valid && !rst;
  assign m_last = m_valid && last_word;
  assign m_i = output_i[phase*16+:16];
  assign m_q = output_q[phase*16+:16];
  integer k;
  always @(posedge clk) begin
    read_valid <= state == SUM;
    pair_valid <= read_valid;
    first <= pair_index == 0;
    first_pair <= first;
    if (rst) begin
      state <= IDLE;
      output_valid <= 0;
      read_valid <= 0;
      pair_valid <= 0;
      pair_index <= 0;
    end else begin
      if (output_valid && m_ready) begin
        phase <= phase + 1'b1;
        if (release_word) output_valid <= 0;
      end
      case (state)
        IDLE:
        if (start) begin
          frame_symbols <= symbols;
          white <= white_seed;
          use_flip <= flip;
          group_index <= 0;
          table_base <= rate == 2 ? 0 : rate == 1 ? 1 : 3;
          last_subgroup <= rate == 2 ? 0 : rate == 1 ? 1 : 3;
          for (k = 0; k < 21; k = k + 1) history[k] <= 0;
          state <= INSERT;
        end
        INSERT: begin
          // Advance once per coded symbol, independent of DAC stalls and SPS.
          if (group_index < frame_symbols && symbol_word[0]) white <= white_next(white_1);
          for (k = 20; k > 0; k = k - 1) history[k] <= history[k-1];
          history[0] <= {group_index < frame_symbols, octant};
          subgroup <= 0;
          pair_index <= 0;
          state <= SUM;
        end
        SUM: begin
          pair_index <= pair_index + 1'b1;
          if (pair_index == 10) state <= PUBLISH;
        end
        PUBLISH:
        if (publish) begin
          phase <= 0;
          output_valid <= 1;
          last_word <= group_index == frame_symbols + 19;
          if (group_index == frame_symbols + 19) state <= IDLE;
          else if (subgroup == last_subgroup) begin
            group_index <= group_index + 1'b1;
            state <= INSERT;
          end else begin
            subgroup <= subgroup + 1'b1;
            pair_index <= 0;
            state <= SUM;
          end
        end
      endcase
    end
  end
endmodule
