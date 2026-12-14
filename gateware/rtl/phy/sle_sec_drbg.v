// SPDX-License-Identifier: AGPL-3.0-only
// SP 800-90A Rev. 1 CTR_DRBG (AES-128, without a derivation function).
// The conditioner supplies a full-entropy 256-bit seed with 256 bits of
// entropy for each instantiate/reseed. AES ports use MSB-first AES byte order.
module sle_sec_drbg #(
    parameter WORD_OUTPUT = 0
) (
    input wire clk,
    input wire reset_n,
    input wire reseed,
    input wire generate_req,
    input wire generate_256,
    input wire generate_private,
    input wire entropy_valid,
    output wire entropy_ready,
    input wire [255:0] entropy_word,
    output wire busy,
    output reg done,
    output reg result_valid,
    output wire [255:0] result,
    input wire [2:0] result_index,
    input wire result_release,
    output wire [31:0] result_word,
    output reg err_unseeded,
    output reg err_reseed_required,
    output wire aes_req,
    input wire aes_grant,
    output wire [127:0] aes_key,
    output wire [127:0] aes_block,
    input wire [127:0] aes_result,
    input wire aes_result_valid,
    input wire scrub_req,
    output reg scrub_done
);
  localparam [3:0] IDLE = 0, ENTROPY = 1, PREPARE = 2, REQUEST = 3,
      RESPONSE = 4, CHECK_PRIVATE = 5, DRAIN = 6, SCRUB_HOLD = 7, READOUT = 8;
  localparam [1:0] GENERATE_FIRST = 0, GENERATE_SECOND = 1, UPDATE_FIRST = 2, UPDATE_SECOND = 3;

  // A private scalar is 1 + candidate, conditioned on candidate < n-1.
  localparam [255:0] ORDER_MINUS_ONE =
      256'hffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632550;
  localparam [48:0] RESEED_LIMIT = 49'd281474976710656;

  reg [3:0] state;
  reg [1:0] phase;
  reg seeded, seeding, two_blocks, private_key;
  reg [127:0] key, counter, next_key;
  reg [1:0] counter_limb;
  reg counter_carry;
  // Instantiation/reseed never overlaps generation. Both use the same limbs.
  reg  [255:0] candidate;
  wire [255:0] seed = candidate;
  reg [48:0] reseed_counter;
  reg [ 2:0] private_limb;
  reg candidate_less, increment_carry;

  // Advance V least-significant limb first in four clocks, even without carry.
  wire [32:0] counter_sum = {1'b0, counter[{counter_limb, 5'b0}+:32]} + counter_carry;
  wire [31:0] limit_limb = ORDER_MINUS_ONE[32*private_limb+:32];
  wire [2:0] read_index = WORD_OUTPUT && state == READOUT ? result_index : private_limb;
  wire [31:0] candidate_limb = candidate[{read_index, 5'b0}+:32];
  wire less = candidate_limb == limit_limb ? candidate_less : candidate_limb < limit_limb;
  wire [31:0] incremented = candidate_limb + 32'd1;
  assign result = result_valid ? candidate : 256'b0;
  assign result_word = WORD_OUTPUT && state == READOUT && !scrub_req ? candidate_limb : 32'b0;

  assign busy = state != IDLE || scrub_req;
  assign entropy_ready = reset_n && !scrub_req && state == ENTROPY;
  assign aes_req = reset_n && !scrub_req && state == REQUEST;
  wire aes_inflight = state == RESPONSE || state == DRAIN;
  wire aes_serving = state == REQUEST || aes_inflight;
  wire aes_draining = reset_n && aes_inflight && !aes_result_valid;
  assign aes_key   = aes_serving ? key : 128'b0;
  assign aes_block = aes_serving ? counter : 128'b0;

  wire take_block = state == RESPONSE && aes_result_valid;
  wire generate_high = take_block && phase == GENERATE_FIRST && two_blocks;
  wire generate_low = take_block && (phase == GENERATE_SECOND ||
      (phase == GENERATE_FIRST && !two_blocks));
  wire clear_words = !reset_n || scrub_req || state == DRAIN ||
      (seeding && take_block && phase == UPDATE_SECOND) ||
      (state == CHECK_PRIVATE && private_limb == 7 && !less && reseed_counter > RESEED_LIMIT) ||
      (WORD_OUTPUT ? state == READOUT && result_release : result_valid);
  genvar word_number;
  generate
    for (word_number = 0; word_number < 8; word_number = word_number + 1) begin : scalar_words
      wire load_generated = word_number < 4 ? generate_low : generate_high;
      always @(posedge clk) begin
        if (clear_words) candidate[word_number*32+:32] <= 0;
        else if (entropy_ready && entropy_valid)
          candidate[word_number*32+:32] <= entropy_word[word_number*32+:32];
        else if (load_generated)
          candidate[word_number*32+:32] <= aes_result[(word_number%4)*32+:32];
        else if (state == CHECK_PRIVATE && increment_carry && private_limb == word_number)
          candidate[word_number*32+:32] <= incremented;
      end
    end
  endgenerate

  always @(posedge clk) begin
    done <= 0;
    result_valid <= 0;
    scrub_done <= 0;
    if (!reset_n || scrub_req || state == DRAIN) begin
      phase <= GENERATE_FIRST;
      seeded <= 0;
      seeding <= 0;
      two_blocks <= 0;
      private_key <= 0;
      if (!aes_draining) begin
        key <= 0;
        counter <= 0;
      end
      next_key <= 0;
      counter_limb <= 0;
      counter_carry <= 1;
      reseed_counter <= 0;
      private_limb <= 0;
      candidate_less <= 0;
      increment_carry <= 0;
      err_unseeded <= 0;
      err_reseed_required <= 0;

      // Once granted, AES8 still streams these ports. Keep them stable until
      // the arbiter returns that block, and discard its result. The owner of
      // the shared AES handles the separate AES8 reset/scrub certificate.
      if (aes_draining) begin
        state <= DRAIN;
      end else begin
        if (!reset_n) state <= IDLE;
        else begin
          state <= scrub_req ? SCRUB_HOLD : IDLE;
          scrub_done <= state != SCRUB_HOLD;
        end
      end
    end else begin
      case (state)
        IDLE:
        if (reseed || generate_req) begin
          err_unseeded <= 0;
          err_reseed_required <= 0;
          if (reseed) begin
            state <= ENTROPY;
          end else if (!seeded || reseed_counter > RESEED_LIMIT) begin
            err_unseeded <= !seeded;
            err_reseed_required <= seeded;
            done <= 1;
          end else begin
            two_blocks <= generate_256 || generate_private;
            private_key <= generate_private;
            phase <= GENERATE_FIRST;
            state <= PREPARE;
          end
        end
        ENTROPY:
        if (entropy_valid) begin
          seeding <= 1;
          phase <= UPDATE_FIRST;
          state <= PREPARE;
        end
        PREPARE: begin
          case (counter_limb)
            2'd0: counter[31:0] <= counter_sum[31:0];
            2'd1: counter[63:32] <= counter_sum[31:0];
            2'd2: counter[95:64] <= counter_sum[31:0];
            default: counter[127:96] <= counter_sum[31:0];
          endcase
          counter_limb  <= counter_limb + 1'b1;
          counter_carry <= counter_limb == 3 || counter_sum[32];
          if (counter_limb == 3) state <= REQUEST;
        end
        REQUEST: if (aes_grant) state <= RESPONSE;
        RESPONSE:
        if (aes_result_valid) begin
          state <= PREPARE;
          case (phase)
            GENERATE_FIRST: begin
              phase <= two_blocks ? GENERATE_SECOND : UPDATE_FIRST;
            end
            GENERATE_SECOND: begin
              phase <= UPDATE_FIRST;
            end
            UPDATE_FIRST: begin
              next_key <= aes_result ^ (seeding ? seed[255:128] : 128'b0);
              phase <= UPDATE_SECOND;
            end
            UPDATE_SECOND: begin
              key <= next_key;
              counter <= aes_result ^ (seeding ? seed[127:0] : 128'b0);
              next_key <= 0;
              if (seeding) begin
                seeded <= 1;
                seeding <= 0;
                reseed_counter <= 1;
                done <= 1;
                state <= IDLE;
              end else begin
                reseed_counter <= reseed_counter + 1'b1;
                if (private_key) begin
                  private_limb <= 0;
                  candidate_less <= 0;
                  increment_carry <= 1;
                  state <= CHECK_PRIVATE;
                end else begin
                  result_valid <= 1;
                  done <= 1;
                  state <= WORD_OUTPUT ? READOUT : IDLE;
                end
              end
            end
          endcase
        end
        CHECK_PRIVATE: begin
          private_limb <= private_limb + 1'b1;
          candidate_less <= less;
          increment_carry <= increment_carry && (&candidate_limb);
          if (private_limb == 7) begin
            if (less) begin
              result_valid <= 1;
              done <= 1;
              state <= WORD_OUTPUT ? READOUT : IDLE;
            end else if (reseed_counter > RESEED_LIMIT) begin
              err_reseed_required <= 1;
              done <= 1;
              state <= IDLE;
            end else begin
              phase <= GENERATE_FIRST;
              state <= PREPARE;
            end
          end
        end
        READOUT:
        if (result_release) begin
          state <= IDLE;
        end
        SCRUB_HOLD: state <= IDLE;
        default: state <= IDLE;
      endcase
    end
  end
endmodule
