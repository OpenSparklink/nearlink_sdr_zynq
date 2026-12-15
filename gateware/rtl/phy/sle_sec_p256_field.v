// SPDX-License-Identifier: AGPL-3.0-only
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
