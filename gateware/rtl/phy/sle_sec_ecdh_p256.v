// SPDX-License-Identifier: AGPL-3.0-only
// P-256 field values and scalars are integers: bits [7:0] are SLE byte 0.
// Latch start in idle, then pulse done after the workspace is erased.
// ECDH only drives shared_x. KEYGEN only drives pub_x and pub_y.
module sle_sec_ecdh_p256 #(
    // A word-port caller supplies synchronous input memories and consumes result limbs.
    parameter WORD_PORT = 0
) (
    input wire clk,
    input wire reset_n,
    input wire start,
    input wire keygen,
    input wire [255:0] priv,
    input wire [255:0] peer_x,
    input wire [255:0] peer_y,
    output wire [3:0] input_index,
    output wire read_private,
    output wire read_peer,
    input wire [31:0] private_word,
    input wire [31:0] peer_word,
    output wire write_result,
    output wire [3:0] result_index,
    output wire [31:0] result_word,
    output wire busy,
    output reg done,
    output reg err_invalid_priv,
    output reg err_invalid_point,
    output reg [255:0] pub_x,
    output reg [255:0] pub_y,
    output reg [255:0] shared_x,
    input wire scrub_req,
    output reg scrub_done
);
  localparam [255:0] PRIME = 256'hffffffff00000001000000000000000000000000ffffffffffffffffffffffff;
  localparam [255:0] ORDER = 256'hffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;
  localparam [255:0] GENERATOR_X =
      256'h6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296;
  localparam [255:0] GENERATOR_Y =
      256'h4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5;
  localparam [255:0] MONT_ONE =
      256'h00000000fffffffeffffffffffffffffffffffff000000000000000000000001;
  localparam [255:0] MONT_RADIX_SQUARED =
      256'h00000004fffffffdfffffffffffffffefffffffbffffffff0000000000000003;
  localparam [255:0] MONT_B = 256'hdc30061d04874834e5a220abf7212ed6acf005cd78843090d89cdf6229c4bddf;
  localparam [255:0] INVERSE_EXPONENT = PRIME - 256'd2;

  localparam [1:0] MUL = 0, ADD = 1, SUB = 2, COPY = 3;
  localparam [4:0] ONE = 0, R = 1, RADIX_SQUARED = 2, B = 3,
      P0X = 4, P0Y = 5, P0Z = 6, P1X = 8, P1Y = 9, P1Z = 10,
      SUM_X = 12, SUM_Y = 13, SUM_Z = 14, T0 = 16, T1 = 17, T2 = 18,
      T3 = 19, T4 = 20, INV = 21, SCALAR_INPUT = 7;
  localparam [6:0] CONVERT = 0, CHECK = 2, CHECK_END = 9,
      POINT = 16, INVERT = 64, SQUARE = 65, PRODUCT = 66,
      FINISH_X = 67, NORMAL_X = 68, NORMAL_Y = 70;
  localparam [3:0] IDLE = 0, LOAD = 1, VALIDATE = 2, FETCH = 3, ISSUE = 4,
      EXECUTE = 5, SWAP_READ = 6, SWAP_CAPTURE = 7, SWAP_FIRST = 8,
      SWAP_SECOND = 9, READ_RESULT = 10, COLLECT = 11, WIPE = 12,
      WIPE_FINISH = 13, SCRUB_HOLD = 14, SCALAR_READ = 15;

  // Instructions are {operation, destination, left operand, right operand}.
  // RCB Algorithm 4 (a = -3) on homogeneous points X/Z, Y/Z. The same
  // complete formula handles addition, doubling and the identity (0:1:0).
  (* rom_style = "block" *) reg [16:0] microcode[0:127];
  reg [16:0] instruction;
  initial begin
    microcode[0]  = {MUL, P1X, P1X, RADIX_SQUARED};
    microcode[1]  = {MUL, P1Y, P1Y, RADIX_SQUARED};
    microcode[2]  = {MUL, T0, P1Y, P1Y};
    microcode[3]  = {MUL, T1, P1X, P1X};
    microcode[4]  = {MUL, T1, T1, P1X};
    microcode[5]  = {ADD, T2, P1X, P1X};
    microcode[6]  = {ADD, T2, T2, P1X};
    microcode[7]  = {SUB, T1, T1, T2};
    microcode[8]  = {ADD, T1, T1, B};
    microcode[9]  = {SUB, T1, T1, T0};

    microcode[16] = {MUL, T0, P0X, P1X};
    microcode[17] = {MUL, T1, P0Y, P1Y};
    microcode[18] = {MUL, T2, P0Z, P1Z};
    microcode[19] = {ADD, T3, P0X, P0Y};
    microcode[20] = {ADD, T4, P1X, P1Y};
    microcode[21] = {MUL, T3, T3, T4};
    microcode[22] = {SUB, T3, T3, T0};
    microcode[23] = {SUB, T3, T3, T1};
    microcode[24] = {ADD, T4, P0Y, P0Z};
    microcode[25] = {ADD, SUM_X, P1Y, P1Z};
    microcode[26] = {MUL, T4, T4, SUM_X};
    microcode[27] = {SUB, T4, T4, T1};
    microcode[28] = {SUB, T4, T4, T2};
    microcode[29] = {ADD, SUM_Y, P0X, P0Z};
    microcode[30] = {ADD, SUM_X, P1X, P1Z};
    microcode[31] = {MUL, SUM_Y, SUM_Y, SUM_X};
    microcode[32] = {SUB, SUM_Y, SUM_Y, T0};
    microcode[33] = {SUB, SUM_Y, SUM_Y, T2};
    microcode[34] = {MUL, SUM_Z, B, T2};
    microcode[35] = {SUB, SUM_X, SUM_Y, SUM_Z};
    microcode[36] = {ADD, SUM_Z, SUM_X, SUM_X};
    microcode[37] = {ADD, SUM_X, SUM_X, SUM_Z};
    microcode[38] = {SUB, SUM_Z, T1, SUM_X};
    microcode[39] = {ADD, SUM_X, T1, SUM_X};
    microcode[40] = {MUL, SUM_Y, B, SUM_Y};
    microcode[41] = {ADD, T1, T2, T2};
    microcode[42] = {ADD, T2, T1, T2};
    microcode[43] = {SUB, SUM_Y, SUM_Y, T2};
    microcode[44] = {SUB, SUM_Y, SUM_Y, T0};
    microcode[45] = {ADD, T1, SUM_Y, SUM_Y};
    microcode[46] = {ADD, SUM_Y, T1, SUM_Y};
    microcode[47] = {ADD, T1, T0, T0};
    microcode[48] = {ADD, T0, T1, T0};
    microcode[49] = {SUB, T0, T0, T2};
    microcode[50] = {MUL, T1, T4, SUM_Y};
    microcode[51] = {MUL, T2, T0, SUM_Y};
    microcode[52] = {MUL, SUM_Y, SUM_X, SUM_Z};
    microcode[53] = {ADD, SUM_Y, SUM_Y, T2};
    microcode[54] = {MUL, SUM_X, T3, SUM_X};
    microcode[55] = {SUB, SUM_X, SUM_X, T1};
    microcode[56] = {MUL, SUM_Z, T4, SUM_Z};
    microcode[57] = {MUL, T1, T3, T0};
    microcode[58] = {ADD, SUM_Z, SUM_Z, T1};
    microcode[59] = {COPY, P1X, SUM_X, ONE};
    microcode[60] = {COPY, P1Y, SUM_Y, ONE};
    microcode[61] = {COPY, P1Z, SUM_Z, ONE};

    microcode[64] = {COPY, INV, R, ONE};
    microcode[65] = {MUL, INV, INV, INV};
    microcode[66] = {MUL, INV, INV, P0Z};
    microcode[67] = {MUL, SUM_X, P0X, INV};
    microcode[68] = {MUL, SUM_X, SUM_X, ONE};
    microcode[69] = {MUL, SUM_Y, P0Y, INV};
    microcode[70] = {MUL, SUM_Y, SUM_Y, ONE};
    microcode[71] = {COPY, T0, P0Z, ONE};
  end
  localparam [6:0] COPY_POINT_END = 61, CHECK_INFINITY = 71;

  reg [3:0] state;
  reg [6:0] pc;
  reg [7:0] address;
  reg keygen_op, doubling, after_step, completing;
  reg invalid_priv, invalid_point;
  reg [7:0] bit_index, exponent_index;
  reg [255:0] scalar;
  reg [511:0] peer;
  reg scalar_nonzero, scalar_less;
  reg point_nonzero, coord_less, x_less;
  reg [31:0] swap_a, swap_b;

  // One synchronous dual-port operand RAM. Each field element occupies eight
  // least-significant-limb-first words, including the loaded curve constants.
  (* ram_style = "block" *) reg [31:0] words[0:255];
  reg [7:0] addr_a, addr_b;
  reg [31:0] read_a, read_b, write_data;
  reg write_enable;
  always @(posedge clk) begin
    if (write_enable) words[addr_a] <= write_data;
    read_a <= words[addr_a];
    read_b <= words[addr_b];
    instruction <= microcode[pc];
  end

  wire [4:0] reg_index = address[7:3];
  wire [2:0] limb = address[2:0];
  wire [31:0] order_limb = ORDER[32*limb+:32];
  wire [31:0] prime_limb = PRIME[32*limb+:32];
  wire [511:0] supplied_peer = {peer_y, peer_x};
  // Look ahead one address so vault and staging BRAMs deliver the limb at LOAD.
  wire [  7:0] next_address = address + 1'b1;
  assign input_index = next_address[3:0];
  assign read_private = state == LOAD && next_address[7:3] == SCALAR_INPUT;
  assign read_peer = state == LOAD && !keygen_op &&
      (next_address[7:3] == P1X || next_address[7:3] == P1Y);
  wire [31:0] peer_limb = WORD_PORT ? peer_word : peer[31:0];
  wire [31:0] scalar_limb = WORD_PORT ? private_word : scalar[{limb, 5'b0}+:32];
  wire late_coord_less = peer_limb == prime_limb ? coord_less : peer_limb < prime_limb;
  reg scalar_bit;
  assign write_result = state == COLLECT && reset_n && !scrub_req;
  assign result_index = {reg_index == SUM_Y, limb};
  assign result_word  = write_result ? read_a : 32'b0;
  wire [31:0] swap_delta = (read_a ^ read_b) & {32{scalar_bit}};

  reg [31:0] init_word;
  always @* begin
    case (reg_index)
      ONE: init_word = {31'b0, limb == 0};
      R, P0Y, P1Z: init_word = MONT_ONE[32*limb+:32];
      RADIX_SQUARED: init_word = MONT_RADIX_SQUARED[32*limb+:32];
      B: init_word = MONT_B[32*limb+:32];
      SCALAR_INPUT: init_word = scalar_limb;
      P1X: init_word = keygen_op ? GENERATOR_X[32*limb+:32] : peer_limb;
      P1Y: init_word = keygen_op ? GENERATOR_Y[32*limb+:32] : peer_limb;
      default: init_word = 0;
    endcase
  end

  // The double reuses the left point for both arguments and writes the left point.
  // This address remapping depends only on the public operation schedule.
  function [4:0] point_reg;
    input [4:0] index;
    begin
      point_reg = index;
      if (doubling && index >= P1X && index <= P1Z) point_reg = index - 5'd4;
    end
  endfunction

  wire [7:0] field_addr_a, field_addr_b;
  wire [31:0] field_write_data;
  wire field_write, field_done, field_zero;
  wire erase = state == WIPE || state == WIPE_FINISH;
  wire abort = scrub_req && state != SCRUB_HOLD && (!erase || completing);
  sle_sec_p256_field field (
      .clk(clk),
      .clear(!reset_n || erase || abort),
      .erase_scratch(state == WIPE && address[7:3] == 0),
      .erase_limb(limb),
      .start(state == ISSUE),
      .operation(instruction[16:15]),
      .dst(point_reg(instruction[14:10])),
      .src_a(point_reg(instruction[9:5])),
      .src_b(point_reg(instruction[4:0])),
      .a_data(read_a),
      .b_data(read_b),
      .a_addr(field_addr_a),
      .b_addr(field_addr_b),
      .write_enable(field_write),
      .write_data(field_write_data),
      .done(field_done),
      .zero(field_zero)
  );

  assign busy = state != IDLE || scrub_req;

  always @* begin
    addr_a = field_addr_a;
    addr_b = field_addr_b;
    write_data = field_write_data;
    write_enable = field_write;
    case (state)
      LOAD: begin
        addr_a = address;
        write_enable = 1;
        write_data = init_word;
      end
      SCALAR_READ: addr_b = {SCALAR_INPUT, bit_index[7:5]};
      SWAP_READ, SWAP_CAPTURE, SWAP_FIRST, SWAP_SECOND: begin
        addr_a = {3'b0, address[4:0]} + {P0X, 3'b0};
        addr_b = {3'b0, address[4:0]} + {P1X, 3'b0};
        if (state == SWAP_FIRST || state == SWAP_SECOND) begin
          addr_a = state == SWAP_FIRST ? addr_a : addr_b;
          write_enable = 1;
          write_data = state == SWAP_FIRST ? swap_a : swap_b;
        end
      end
      READ_RESULT, COLLECT: addr_a = address;
      WIPE, WIPE_FINISH: begin
        addr_a = state == WIPE ? address : 8'b0;
        addr_b = 0;
        write_data = 0;
        write_enable = state == WIPE;
      end
      default: begin
      end
    endcase
    if (!reset_n || abort) write_enable = 0;
  end

  always @(posedge clk) begin
    done <= 0;
    scrub_done <= 0;

    if (!reset_n || abort || erase) begin
      scalar <= 0;
      peer <= 0;
      scalar_bit <= 0;
      swap_a <= 0;
      swap_b <= 0;
      scalar_nonzero <= 0;
      scalar_less <= 0;
      coord_less <= 0;
      x_less <= 0;
      point_nonzero <= 0;
      bit_index <= 0;
      exponent_index <= 0;
      keygen_op <= 0;
      doubling <= 0;
      after_step <= 0;
      pc <= 0;
    end

    if (!reset_n || abort) begin
      pub_x <= 0;
      pub_y <= 0;
      shared_x <= 0;
      err_invalid_priv <= 0;
      err_invalid_point <= 0;
      invalid_priv <= 0;
      invalid_point <= 0;
      completing <= 0;
      address <= 0;
      state <= WIPE;
    end else begin
      case (state)
        IDLE:
        if (start) begin
          if (!WORD_PORT) begin
            scalar <= priv;
            peer   <= supplied_peer;
          end
          keygen_op <= keygen;
          err_invalid_priv <= 0;
          err_invalid_point <= 0;
          pub_x <= 0;
          pub_y <= 0;
          shared_x <= 0;
          address <= 0;
          state <= LOAD;
        end
        LOAD: begin
          address <= address + 1'b1;
          if (reg_index == SCALAR_INPUT) begin
            scalar_nonzero <= scalar_nonzero || scalar_limb != 0;
            if (scalar_limb != order_limb) scalar_less <= scalar_limb < order_limb;
          end
          if (reg_index == P1X || reg_index == P1Y) begin
            if (!WORD_PORT) peer <= {32'b0, peer[511:32]};
            point_nonzero <= point_nonzero || peer_limb != 0;
            coord_less <= late_coord_less;
            if (reg_index == P1X && limb == 7) begin
              x_less <= late_coord_less;
              coord_less <= 0;
            end
          end
          if (reg_index == P1Z && limb == 7) state <= VALIDATE;
        end
        VALIDATE: begin
          pc <= CONVERT;
          state <= FETCH;
          if (!scalar_nonzero || !scalar_less || (!keygen_op &&
              (!point_nonzero || !x_less || !coord_less))) begin
            invalid_priv <= !scalar_nonzero || !scalar_less;
            invalid_point <= !keygen_op && (!point_nonzero || !x_less || !coord_less);
            completing <= 1;
            address <= 0;
            state <= WIPE;
          end
        end
        FETCH: state <= ISSUE;
        ISSUE: state <= EXECUTE;
        EXECUTE:
        if (field_done) begin
          state <= FETCH;
          pc <= pc + 1'b1;
          case (pc)
            CHECK, CHECK_END:
            if ((pc == CHECK && keygen_op) || pc == CHECK_END) begin
              // CHECK also computes the first term of the curve check.
              if (pc == CHECK_END && !field_zero) begin
                invalid_point <= 1;
                completing <= 1;
                address <= 0;
                state <= WIPE;
              end else begin
                bit_index <= 255;
                address <= 0;
                state <= SCALAR_READ;
              end
            end
            COPY_POINT_END:
            if (!doubling) begin
              doubling <= 1;
              pc <= POINT;
            end else begin
              doubling <= 0;
              after_step <= 1;
              address <= 0;
              state <= SCALAR_READ;
            end
            CHECK_INFINITY:
            if (field_zero) begin
              invalid_point <= 1;
              completing <= 1;
              address <= 0;
              state <= WIPE;
            end else begin
              exponent_index <= 255;
              pc <= INVERT;
            end
            SQUARE, PRODUCT:
            if (pc == PRODUCT || !INVERSE_EXPONENT[exponent_index]) begin
              exponent_index <= exponent_index - 1'b1;
              pc <= exponent_index == 0 ? FINISH_X : SQUARE;
            end
            NORMAL_X, NORMAL_Y:
            if (!keygen_op || pc == NORMAL_Y) begin
              address <= {SUM_X, 3'b0};
              state   <= READ_RESULT;
            end
            default: begin
            end
          endcase
        end
        SCALAR_READ: state <= SWAP_READ;
        SWAP_READ: begin
          if (address == 0) scalar_bit <= read_b[bit_index[4:0]];
          state <= SWAP_CAPTURE;
        end
        SWAP_CAPTURE: begin
          swap_a <= read_a ^ swap_delta;
          swap_b <= read_b ^ swap_delta;
          state  <= SWAP_FIRST;
        end
        SWAP_FIRST: state <= SWAP_SECOND;
        SWAP_SECOND: begin
          address <= address + 1'b1;
          state   <= SWAP_READ;
          if (address == 23) begin
            if (after_step) begin
              bit_index <= bit_index - 1'b1;
              after_step <= 0;
              if (bit_index == 0) begin
                pc <= CHECK_INFINITY;
                state <= FETCH;
              end else begin
                address <= 0;
                state   <= SCALAR_READ;
              end
            end else begin
              pc <= POINT;
              state <= FETCH;
            end
          end
        end
        READ_RESULT: state <= COLLECT;
        COLLECT: begin
          if (!WORD_PORT) begin
            if (!keygen_op) shared_x[{limb, 5'b0}+:32] <= read_a;
            else if (reg_index == SUM_X) pub_x[{limb, 5'b0}+:32] <= read_a;
            else pub_y[{limb, 5'b0}+:32] <= read_a;
          end
          address <= address + 1'b1;
          state   <= READ_RESULT;
          if (limb == 7 && (!keygen_op || reg_index == SUM_Y)) begin
            completing <= 1;
            address <= 0;
            state <= WIPE;
          end
        end
        WIPE: begin
          address <= address + 1'b1;
          if (&address) state <= WIPE_FINISH;
        end
        WIPE_FINISH: begin
          if (completing) begin
            done <= 1;
            err_invalid_priv <= invalid_priv;
            err_invalid_point <= invalid_point;
          end else scrub_done <= 1;
          invalid_priv <= 0;
          invalid_point <= 0;
          completing <= 0;
          state <= scrub_req ? SCRUB_HOLD : IDLE;
        end
        SCRUB_HOLD: if (!scrub_req) state <= IDLE;
        default: state <= WIPE;
      endcase
    end
  end
endmodule

// Word-serial field operations over the P-256 prime. The Montgomery loop
// retires one 32-bit limb per cycle after the independent product stages.
module sle_sec_p256_field (
    input wire clk,
    input wire clear,
    input wire erase_scratch,
    input wire [2:0] erase_limb,
    input wire start,
    input wire [1:0] operation,
    input wire [4:0] dst,
    input wire [4:0] src_a,
    input wire [4:0] src_b,
    input wire [31:0] a_data,
    input wire [31:0] b_data,
    output reg [7:0] a_addr,
    output reg [7:0] b_addr,
    output wire write_enable,
    output wire [31:0] write_data,
    output reg done,
    output reg zero
);
  localparam [1:0] MUL = 0, ADD = 1, SUB = 2, COPY = 3;
  localparam [3:0] IDLE = 0, BASIC_READ = 1, BASIC_CAPTURE = 2,
      REDUCE = 3, WRITE_RESULT = 4, B_READ = 5, B_CAPTURE = 6, Q_JOIN = 7,
      Q_READY = 8, FEED = 9, DRAIN = 10, TOP = 11, Q_MULTIPLE = 12;

  reg [3:0] state;
  reg [1:0] op;
  reg [4:0] target, source_a, source_b;
  reg [2:0] index, outer;
  reg add_carry, use_reduced;
  reg [1:0] accumulator_top;
  reg [31:0] b_word, base_zero, q_times_max_lo, q_times_max_hi;
  (* use_dsp = "yes" *) reg [31:0] q_word, q_product;
  reg [32:0] mont_carry;
  (* ram_style = "distributed" *) reg [31:0] accumulator[0:7], reduced[0:7];

  function [31:0] modulus;
    input [2:0] limb;
    begin
      case (limb)
        0, 1, 2, 7: modulus = 32'hffffffff;
        6: modulus = 32'd1;
        default: modulus = 0;
      endcase
    end
  endfunction

  reg read_valid, partial_valid, cross_valid, product_valid, sum_valid;
  reg [2:0] read_limb, partial_limb, cross_limb, product_limb, sum_limb;
  (* use_dsp = "yes" *) reg [31:0] ab_ll, ab_lh, ab_hl, ab_hh;
  reg [31:0] partial_t, cross_t, product_t;
  reg [63:0] ab_outer, qp_product;
  // These registered sums have no limb-to-limb dependency. Use DSP48s for
  // the pipeline stages and leave the carry recurrence in the fabric.
  (* use_dsp = "yes" *)reg [47:0] ab_high;
  reg [15:0] ab_low;
  (* use_dsp = "yes" *) reg [32:0] ab_cross, sum_high;
  (* use_dsp = "yes" *) reg [33:0] sum_low;

  wire [63:0] ab_product = {ab_high, ab_low};
  wire [2:0] scratch_index = read_valid ? read_limb : index;
  wire [31:0] raw_word = accumulator[scratch_index];
  wire [31:0] multiplier_b = state == B_CAPTURE ? b_data : b_word;
  wire [32:0] ab_middle = {1'b0, ab_lh} + {1'b0, ab_hl};
  // P-256's prime limbs are only 0, 1 and 2^32-1. Delay the limb
  // index alongside A*b and select the precomputed multiple of q.
  wire [31:0] product_modulus = modulus(cross_limb);

  // q = (T[0] + A[0]*b) mod 2^32 because -p[0]^-1 is 1.
  // Each row then computes (T + A*b + q*p) >> 32. Split the
  // carry-independent sum before the limb-to-limb carry recurrence.
  wire [33:0] mont_low = sum_low + {2'b0, mont_carry[31:0]};
  wire [32:0] mont_high = sum_high + {31'b0, mont_low[33:32]} + {32'b0, mont_carry[32]};
  wire [33:0] top_sum = {1'b0, mont_carry} + {32'b0, accumulator_top};

  wire [31:0] add_a = state == REDUCE ? raw_word : a_data;
  wire [31:0] add_b = state == REDUCE ? modulus(index) : b_data;
  wire negate_b = (state == REDUCE) != (op == SUB);
  wire [32:0] addition = {1'b0, add_a} + {1'b0, add_b ^ {32{negate_b}}} + {32'b0, add_carry};

  assign write_enable = state == WRITE_RESULT;
  assign write_data   = use_reduced ? reduced[index] : raw_word;

  // One write port lets the small accumulator map to distributed RAM.
  wire store_limb = sum_valid && sum_limb != 0;
  reg [2:0] accumulator_address;
  reg [31:0] accumulator_data;
  always @* begin
    accumulator_address = index;
    accumulator_data = op == COPY ? a_data : addition[31:0];
    if (store_limb) begin
      accumulator_address = sum_limb - 3'd1;
      accumulator_data = mont_low[31:0];
    end
    if (state == TOP) begin
      accumulator_address = 7;
      accumulator_data = top_sum[31:0];
    end
    if (erase_scratch) begin
      accumulator_address = erase_limb;
      accumulator_data = 0;
    end
  end

  always @* begin
    a_addr = {source_a, index};
    b_addr = {source_b, index};
    case (state)
      B_READ, B_CAPTURE: begin
        a_addr = {source_a, 3'b0};
        b_addr = {source_b, outer};
      end
      WRITE_RESULT: a_addr = {target, index};
      default: begin
      end
    endcase
  end

  always @(posedge clk) begin
    if (erase_scratch || state == BASIC_CAPTURE || store_limb || state == TOP)
      accumulator[accumulator_address] <= accumulator_data;
    if (erase_scratch || state == REDUCE)
      reduced[erase_scratch ? erase_limb : index] <= erase_scratch ? 32'b0 : addition[31:0];
  end

  always @(posedge clk) begin
    if (clear) begin
      read_valid <= 0;
      partial_valid <= 0;
      cross_valid <= 0;
      product_valid <= 0;
      sum_valid <= 0;
      read_limb <= 0;
      partial_limb <= 0;
      cross_limb <= 0;
      product_limb <= 0;
      sum_limb <= 0;
      ab_ll <= 0;
      ab_lh <= 0;
      ab_hl <= 0;
      ab_hh <= 0;
      partial_t <= 0;
      cross_t <= 0;
      product_t <= 0;
      ab_outer <= 0;
      ab_cross <= 0;
      ab_high <= 0;
      ab_low <= 0;
      qp_product <= 0;
      sum_low <= 0;
      sum_high <= 0;
    end else begin
      read_valid <= state == FEED;
      partial_valid <= read_valid;
      cross_valid <= partial_valid;
      product_valid <= cross_valid;
      sum_valid <= product_valid;
      if (state == FEED) read_limb <= index;

      if (state == B_CAPTURE || read_valid) begin
        ab_ll <= a_data[15:0] * multiplier_b[15:0];
        ab_lh <= a_data[15:0] * multiplier_b[31:16];
        ab_hl <= a_data[31:16] * multiplier_b[15:0];
        ab_hh <= a_data[31:16] * multiplier_b[31:16];
      end
      if (read_valid) begin
        partial_limb <= read_limb;
        partial_t <= outer == 0 ? 32'b0 : raw_word;
      end
      if (partial_valid) begin
        ab_outer <= {ab_hh, ab_ll};
        ab_cross <= ab_middle;
        cross_t <= partial_t;
        cross_limb <= partial_limb;
      end
      if (cross_valid) begin
        // The cross term leaves the low 16 bits unchanged. Isolate them
        // so the upper add fits a single 48-bit DSP accumulator.
        ab_high <= ab_outer[63:16] + {15'b0, ab_cross};
        ab_low  <= ab_outer[15:0];
        if (product_modulus[31]) qp_product <= {q_times_max_hi, q_times_max_lo};
        else qp_product <= {32'b0, q_word & {32{product_modulus[0]}}};
        product_t <= cross_t;
        product_limb <= cross_limb;
      end
      if (product_valid) begin
        sum_low  <= {2'b0, ab_product[31:0]} + {2'b0, qp_product[31:0]} + {2'b0, product_t};
        sum_high <= {1'b0, ab_product[63:32]} + {1'b0, qp_product[63:32]};
        sum_limb <= product_limb;
      end
    end
  end

  always @(posedge clk) begin
    done <= 0;
    if (clear) begin
      state <= IDLE;
      op <= 0;
      source_a <= 0;
      source_b <= 0;
      target <= 0;
      index <= 0;
      outer <= 0;
      add_carry <= 0;
      use_reduced <= 0;
      accumulator_top <= 0;
      b_word <= 0;
      base_zero <= 0;
      q_product <= 0;
      q_word <= 0;
      q_times_max_lo <= 0;
      q_times_max_hi <= 0;
      mont_carry <= 0;
      zero <= 0;
    end else begin
      if (sum_valid) mont_carry <= mont_high;
      case (state)
        IDLE:
        if (start) begin
          op <= operation;
          source_a <= src_a;
          source_b <= src_b;
          target <= dst;
          index <= 0;
          outer <= 0;
          accumulator_top <= 0;
          add_carry <= operation == SUB;
          use_reduced <= 0;
          zero <= 1;
          state <= operation == MUL ? B_READ : BASIC_READ;
        end
        BASIC_READ: state <= BASIC_CAPTURE;
        BASIC_CAPTURE: begin
          index <= index + 1'b1;
          add_carry <= addition[32];
          state <= BASIC_READ;
          if (index == 7) begin
            if (op == COPY) state <= WRITE_RESULT;
            else begin
              accumulator_top <= {1'b0, op == ADD && addition[32]};
              use_reduced <= op == SUB && !addition[32];
              add_carry <= op != SUB;
              state <= REDUCE;
            end
          end
        end
        REDUCE: begin
          index <= index + 1'b1;
          add_carry <= addition[32];
          if (index == 7) begin
            if (op != SUB) use_reduced <= accumulator_top != 0 || addition[32];
            state <= WRITE_RESULT;
          end
        end
        WRITE_RESULT: begin
          index <= index + 1'b1;
          zero  <= zero && write_data == 0;
          if (index == 7) begin
            done  <= 1;
            state <= IDLE;
          end
        end
        B_READ: state <= B_CAPTURE;
        B_CAPTURE: begin
          b_word <= b_data;
          base_zero <= outer == 0 ? 32'b0 : raw_word;
          state <= Q_JOIN;
        end
        Q_JOIN: begin
          q_product <= ab_ll + {ab_middle[15:0], 16'b0};
          state <= Q_READY;
        end
        Q_READY: begin
          q_word <= q_product + base_zero;
          mont_carry <= 0;
          state <= Q_MULTIPLE;
        end
        Q_MULTIPLE: begin
          q_times_max_lo <= -q_word;
          q_times_max_hi <= q_word == 0 ? 32'b0 : q_word - 1'b1;
          state <= FEED;
        end
        FEED: begin
          index <= index + 1'b1;
          if (index == 7) state <= DRAIN;
        end
        DRAIN: if (sum_valid && sum_limb == 7) state <= TOP;
        TOP: begin
          accumulator_top <= top_sum[33:32];
          outer <= outer + 1'b1;
          if (outer == 7) begin
            add_carry <= 1;
            state <= REDUCE;
          end else state <= B_READ;
        end
        default: state <= IDLE;
      endcase
    end
  end
endmodule
