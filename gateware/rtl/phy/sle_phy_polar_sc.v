// SPDX-License-Identifier: AGPL-3.0-only
// Min-sum successive cancellation in natural codeword and natural u order.
// Pulse start while idle for one block; log_n=6..10, 1<=k<=2**log_n.
// Accept one signed LLR per llr_valid && llr_ready, positive favours zero.
// bit_valid marks each of the k information decisions. done is asserted with
// the last decision. Synchronous reset aborts the whole block and its output.
// Only the explicitly selected legacy factory K40 projection freezes u[11]=1.
module sle_phy_polar_sc #(
    parameter GENERAL_K = 1
) (
    input wire clk,
    rst,
    start,
    input wire [3:0] log_n,
    input wire [10:0] k,
    input wire frozen_one_11,
    input wire llr_valid,
    input wire signed [7:0] llr,
    output wire llr_ready,
    busy,
    output reg bit_valid,
    bit_out,
    done
);
  localparam W = 12;
  localparam V = 8 * W;
  localparam signed [W-1:0] MaxLlr = {1'b0, {(W - 1) {1'b1}}};
  localparam signed [W-1:0] MinLlr = -MaxLlr;

  localparam Idle=0, Load=1, Left=2, Right=3, Merge=4, VectorEnd=5,
    Half=6, PairLeft=7, PairRight=8, Ascend=9, Drain=10;
  reg [3:0] state;
  assign llr_ready = state == Load;
  assign busy = state != Idle;

  reg [7:0] root_words, span;
  reg [6:0] first_word, word_index;
  wire [7:0] half_words = span >> 1;
  reg [10:0] block_k;
  reg force_11;
  reg [9:0] load_index;
  reg [V-W-1:0] load_shift;
  wire [W-1:0] sample = {{(W - 8) {llr[7]}}, llr};
  wire [V-1:0] load_word = {sample, load_shift};
  wire write_load = llr_ready && llr_valid && (&load_index[2:0]);

  // Word span doubles as this level's base address. Only the current path
  // needs storage. Two copies share one write and each serve one parent read.
  (* ram_style = "block" *) reg [V-1:0] alpha_left[0:255];
  (* ram_style = "block" *) reg [V-1:0] alpha_right[0:255];
  reg [7:0] beta[0:127];
  reg [V-1:0] a_q, b_q;
  reg [7:0] beta_left_q, beta_right_q;
  reg pending, merge_q, right_q;
  reg [7:0] dst_q;
  wire vector_op = state == Left || state == Right || state == Merge;
  wire [7:0] left_address = span + word_index;
  wire [6:0] beta_address = first_word + word_index;
  wire [V-1:0] vector_result;
  wire alpha_write = write_load || (pending && !merge_q);
  wire [7:0] alpha_write_address = write_load ? root_words + {1'b0, load_index[9:3]} : dst_q;
  wire [V-1:0] alpha_write_data = write_load ? load_word : vector_result;
  always @(posedge clk) begin
    if (alpha_write) begin
      alpha_left[alpha_write_address]  <= alpha_write_data;
      alpha_right[alpha_write_address] <= alpha_write_data;
    end
    a_q <= alpha_left[left_address];
    b_q <= alpha_right[left_address+half_words];
  end
  always @(posedge clk) begin
    beta_left_q  <= beta[beta_address];
    beta_right_q <= beta[beta_address+half_words[6:0]];
    if (vector_op) begin
      merge_q <= state == Merge;
      right_q <= state == Right;
      dst_q   <= state == Merge ? {1'b0, beta_address} : half_words + word_index;
    end
    pending <= !rst && vector_op;
  end
  genvar lane;

  reg [V-1:0] leaf_alpha;
  reg [4*W-1:0] half_alpha;
  reg high_half;
  reg [7:0] decisions;
  wire [3:0] encode_low;
  function [3:0] encode4;
    input [3:0] u;
    begin
      encode4 = {u[3], u[2] ^ u[3], u[1] ^ u[3], ^u};
    end
  endfunction
  assign encode_low = encode4(decisions[3:0]);
  wire [1:0] left_pair = high_half ? decisions[5:4] : decisions[1:0];
  wire [1:0] left_beta = {left_pair[1], ^left_pair};

  // The last pipelined word still uses a_q/b_q in VectorEnd. The leaf
  // states reuse the low lanes once that word has reached leaf_alpha.
  reg [V-1:0] lane_a, lane_b;
  reg [7:0] lane_beta;
  reg use_g;
  always @* begin
    lane_a = a_q;
    lane_b = b_q;
    lane_beta = beta_left_q;
    use_g = right_q;
    case (state)
      Half: begin
        lane_a[0+:4*W] = leaf_alpha[0+:4*W];
        lane_b[0+:4*W] = leaf_alpha[4*W+:4*W];
        lane_beta[3:0] = encode_low;
        use_g = high_half;
      end
      PairLeft, PairRight: begin
        lane_a[0+:2*W] = half_alpha[0+:2*W];
        lane_b[0+:2*W] = half_alpha[2*W+:2*W];
        lane_beta[1:0] = left_beta;
        use_g = state == PairRight;
      end
      default: ;
    endcase
  end
  generate
    for (lane = 0; lane < 8; lane = lane + 1) begin : gen_vector
      wire signed [W-1:0] a = lane_a[lane*W+:W], b = lane_b[lane*W+:W];
      wire subtract = lane_beta[lane];
      // All inputs are sign-extended bytes or saturated to +/-MaxLlr.
      // The signs of b+a and b-a agree when |b| dominates (ties can
      // select either). Reuse those two sums for both f and g.
      (* use_dsp = "yes" *) wire signed [W:0] plus = b + a;
      (* use_dsp = "yes" *) wire signed [W:0] minus = b - a;
      wire take_a = plus[W] == minus[W];
      wire signed [W-1:0] smaller = take_a ? a : b;
      wire negate = take_a ? b[W-1] : a[W-1];
      wire signed [W-1:0] f = negate ? -smaller : smaller;
      wire signed [W:0] sum = subtract ? minus : plus;
      wire signed [W-1:0] g = sum > MaxLlr ? MaxLlr : sum < MinLlr ? MinLlr : sum[W-1:0];
      assign vector_result[lane*W+:W] = use_g ? g : f;
    end
  endgenerate

  wire [ 6:0] child_first = first_word + (right_q ? half_words[6:0] : 7'd0);
  wire [ 7:0] rank_address = root_words + ((state == VectorEnd) ? child_first : first_word);
  wire [7:0] frozen;
  sle_phy_polar_rank #(
      .GENERAL_K(GENERAL_K)
  ) rank_rom (
      .clk(clk),
      .address(rank_address),
      .n_words(root_words),
      .k(block_k),
      .ranks(),
      .frozen(frozen)
  );
  wire [7:0] information = ~frozen;
  wire [2:0] pair_index = {high_half, state == PairRight, 1'b0};
  wire signed [W-1:0] p = vector_result[0+:W], q = vector_result[W+:W];
  wire bit0 = information[pair_index] && p != 0 && q != 0 && (p[W-1] ^ q[W-1]);
  wire frozen_bit1 = force_11 && first_word == 1 && pair_index == 2;
  // A set bit0 already guarantees nonzero operands of opposite signs.
  wire signed [W:0] pair_sum = p + q;
  wire bit1 = information[pair_index+3'd1] ? (bit0 ? q[W-1] : pair_sum[W]) : frozen_bit1;
  wire [1:0] pair_decision = {bit1, bit0};
  wire [7:0] leaf_bits = {pair_decision, decisions[5:0]};
  wire [3:0] encode_high = encode4(leaf_bits[7:4]);
  wire leaf_write = state == PairRight && high_half;

  always @(posedge clk) begin
    if (leaf_write) beta[first_word] <= {encode_high, encode_low ^ encode_high};
    else if (pending && merge_q) beta[dst_q[6:0]] <= beta_left_q ^ beta_right_q;
  end

  reg [7:0] emit_mask, emit_bits;
  reg [3:0] emit_count;
  always @(posedge clk) begin
    bit_valid <= 0;
    done <= 0;
    if (rst) begin
      state <= Idle;
      emit_count <= 0;
      bit_out <= 0;
    end else begin
      if (emit_count != 0) begin
        bit_valid <= emit_mask[0];
        bit_out <= emit_bits[0];
        emit_count <= emit_count - 1'b1;
        emit_mask <= emit_mask >> 1;
        emit_bits <= emit_bits >> 1;
      end
      case (state)
        Idle:
        if (start) begin
          root_words <= 8'd1 << (log_n - 3'd3);
          block_k <= k;
          force_11 <= frozen_one_11;
          load_index <= 0;
          state <= Load;
        end
        Load:
        if (llr_valid) begin
          load_shift <= load_word[V-1:W];
          load_index <= load_index + 1'b1;
          if (write_load && {1'b0, load_index[9:3]} == root_words - 1'b1) begin
            span <= root_words;
            first_word <= 0;
            word_index <= 0;
            state <= Left;
          end
        end
        Left, Right, Merge: begin
          if ({1'b0, word_index} == half_words - 1'b1) begin
            word_index <= 0;
            state <= VectorEnd;
          end else word_index <= word_index + 1'b1;
        end
        VectorEnd: begin
          if (merge_q) state <= Ascend;
          else begin
            span <= half_words;
            first_word <= child_first;
            if (half_words == 1) begin
              leaf_alpha <= vector_result;
              high_half <= 0;
              state <= Half;
            end else state <= Left;
          end
        end
        Half: begin
          half_alpha <= vector_result[0+:4*W];
          state <= PairLeft;
        end
        PairLeft: begin
          if (high_half) decisions[5:4] <= pair_decision;
          else decisions[1:0] <= pair_decision;
          state <= PairRight;
        end
        PairRight: begin
          if (!high_half) begin
            decisions[3:2] <= pair_decision;
            high_half <= 1;
            state <= Half;
          end else begin
            emit_bits <= leaf_bits;
            emit_mask <= information;
            emit_count <= 8;
            state <= ({1'b0, first_word} == root_words - 1'b1) ? Drain : Ascend;
          end
        end
        Ascend: begin
          // A right child's start has its span bit set. Re-encode its
          // parent for the next g step; a completed left child starts g.
          if (|(first_word & span[6:0])) begin
            first_word <= first_word - span[6:0];
            state <= Merge;
          end else state <= Right;
          span <= span << 1;
        end
        Drain:
        if (emit_count == 1) begin
          done  <= 1;
          state <= Idle;
        end
        default: state <= Idle;
      endcase
    end
  end
endmodule
