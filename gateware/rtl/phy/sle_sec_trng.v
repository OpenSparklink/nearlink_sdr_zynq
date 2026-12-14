// SPDX-License-Identifier: AGPL-3.0-only
module sle_sec_trng #(
    parameter integer SYNTH_RO = 1
) (
    input wire clk,
    input wire reset_n,
    input wire scrub_req,
    input wire test_bit_valid,
    input wire test_bit,
    output wire entropy_valid,
    input wire entropy_ready,
    output reg [255:0] entropy_word,
    output reg entropy_fault
);
  wire raw_valid, raw_bit;
  genvar ring, stage;
  generate
    if (SYNTH_RO) begin : oscillator
      wire [7:0] sampled;
      reg  [9:0] divider;
      reg        parity_acc;
      for (ring = 0; ring < 8; ring = ring + 1) begin : ro_ring
        localparam integer STAGES = 5 + 2 * ring;
        (* DONT_TOUCH = "TRUE", ALLOW_COMBINATORIAL_LOOPS = "TRUE" *) wire [STAGES-1:0] feedback;
        for (stage = 0; stage < STAGES; stage = stage + 1) begin : ro_stage
          (* DONT_TOUCH = "TRUE" *) LUT1 #(
              .INIT(2'b01)
          ) inverter (
              .I0(feedback[(stage+STAGES-1)%STAGES]),
              .O (feedback[stage])
          );
        end
        (* ASYNC_REG = "TRUE" *) reg sync_ff0, sync_ff1;
        always @(posedge clk) begin
          sync_ff0 <= feedback[0];
          sync_ff1 <= sync_ff0;
        end
        assign sampled[ring] = sync_ff1;
      end

      wire sub_sample = &divider[5:0];
      wire step_parity = ^sampled;
      assign raw_valid = &divider;
      assign raw_bit   = parity_acc ^ step_parity;
      always @(posedge clk) begin
        if (!reset_n) begin
          divider    <= 0;
          parity_acc <= 0;
        end else begin
          divider <= divider + 1'b1;
          if (raw_valid) parity_acc <= 0;
          else if (sub_sample) parity_acc <= parity_acc ^ step_parity;
        end
      end
    end else begin : injected
      assign raw_valid = test_bit_valid;
      assign raw_bit   = test_bit;
    end
  endgenerate

  reg last_bit;
  reg [5:0] repetitions;
  reg [8:0] window_index;
  reg window_first;
  reg [8:0] window_matches;
  reg startup_window_done, startup_passed;

  // SP 800-90B RCT and a two-sided APT on the unconditioned samples. The
  // first sample in each 512-sample window is the APT reference symbol.
  wire [9:0] matches_with_sample = {1'b0, window_matches} + {9'b0, raw_bit == window_first};
  wire end_window = &window_index;
  wire health_fail = raw_valid && ((raw_bit == last_bit && repetitions == 6'd39) ||
      (end_window && (matches_with_sample < 10'd180 || matches_with_sample > 10'd332)));

  always @(posedge clk) begin
    if (!reset_n) begin
      entropy_fault       <= 0;
      last_bit            <= 0;
      repetitions         <= 0;
      window_index        <= 0;
      window_first        <= 0;
      window_matches      <= 0;
      startup_window_done <= 0;
      startup_passed      <= 0;
    end else if (raw_valid && !entropy_fault) begin
      if (health_fail) entropy_fault <= 1;
      last_bit <= raw_bit;
      repetitions <= raw_bit == last_bit ? repetitions + 1'b1 : 6'd1;
      window_index <= window_index + 1'b1;
      if (window_index == 0) begin
        window_first   <= raw_bit;
        window_matches <= 1;
      end else if (end_window) begin
        // Qualify 1024 successive raw samples before gathering the first word.
        startup_window_done <= 1;
        if (startup_window_done && !health_fail) startup_passed <= 1;
      end else if (raw_bit == window_first) begin
        window_matches <= window_matches + 1'b1;
      end
    end
  end

  reg have_first, first_bit, word_pending;
  reg [7:0] bit_index;
  // A fault detected on the handshake cycle takes precedence over delivery.
  assign entropy_valid = reset_n && !scrub_req && !entropy_fault && !health_fail && word_pending;
  always @(posedge clk) begin
    if (!reset_n || scrub_req || entropy_fault || health_fail || (word_pending && entropy_ready)) begin
      have_first   <= 0;
      first_bit    <= 0;
      word_pending <= 0;
      bit_index    <= 0;
      entropy_word <= 0;
    end else if (startup_passed && raw_valid && !word_pending) begin
      // Von Neumann debiasing: emit the first sample of unequal pairs.
      have_first <= !have_first;
      if (!have_first) begin
        first_bit <= raw_bit;
      end else if (first_bit != raw_bit) begin
        entropy_word <= {entropy_word[254:0], first_bit};
        bit_index    <= bit_index + 1'b1;
        word_pending <= &bit_index;
      end
    end
  end
endmodule
