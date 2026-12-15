// SPDX-License-Identifier: AGPL-3.0-only
// Engineering receiver algorithm, not a receiver mandated by the standard.
// Profile: signed 16-bit IQ, centre frequency, 4 MSps, no NCO/software FIR.
// im = q*prev_i - i*prev_q; re = i*prev_i + q*prev_q.
// Integer zero has no sign: bit = im>0 || (im==0 && re<0).
// Optional engineering candidate: [1,2,1]/4 IQ smoothing before lag1.
// Floor rounding, one-sample group delay, tags refer to the centre sample.
// Disabled by default pending board validation; never a standard requirement.
module sle_phy_fm_discriminator #(
    parameter integer IQ_SMOOTH = 0
) (
    input wire clk,
    input wire rst,
    input wire cancel,
    input wire s_valid,
    output wire s_ready,
    input wire signed [15:0] s_i,
    input wire signed [15:0] s_q,
    input wire [63:0] s_sample,
    output wire m_valid,
    input wire m_ready,
    output wire m_bit,
    output reg [63:0] m_sample,
    output reg [31:0] discontinuities,
    output reg primed,
    output reg m_discontinuity
);
  reg signed [15:0] prev_i, prev_q;
  reg [63:0] prev_sample;
  reg segment_first;
  reg product_valid, sum_valid, decision_valid;
  reg [63:0] product_sample, sum_sample;
  reg product_first, sum_first;
  reg signed [15:0] raw_i1, raw_q1, raw_i2, raw_q2;
  reg [1:0] history_count;
  // Extend before addition. The second term is the centre tap times two.
  (* use_dsp = "yes" *) wire signed [16:0] outer_i = s_i + raw_i2;
  (* use_dsp = "yes" *) wire signed [16:0] outer_q = s_q + raw_q2;
  (* use_dsp = "yes" *) wire signed [17:0] smooth_i = outer_i + $signed({raw_i1, 1'b0});
  (* use_dsp = "yes" *) wire signed [17:0] smooth_q = outer_q + $signed({raw_q1, 1'b0});
  wire signed [15:0] current_i = IQ_SMOOTH ? (smooth_i >>> 2) : s_i;
  wire signed [15:0] current_q = IQ_SMOOTH ? (smooth_q >>> 2) : s_q;

  // A single enable freezes every stage and prev together on output stall.
  // No input FIFO: the upstream must obey s_ready or report lost samples.
  wire advance = !decision_valid || m_ready;
  wire control = rst || cancel;
  wire contiguous = primed && prev_sample != 64'hffffffffffffffff &&
        s_sample == prev_sample + 64'd1;
  assign s_ready = advance && !control;
  assign m_valid = decision_valid && !control;

  // Invalid arithmetic stages may change on advance. Only the valid/tag
  // pipeline qualifies a decision. All arithmetic and stream state freeze together.
  sle_phy_lag1 arithmetic (
      .clk(clk),
      .reset(control),
      .clk_enable(advance),
      .i(current_i),
      .q(current_q),
      .prev_i(prev_i),
      .prev_q(prev_q),
      .ce_out(),
      .bit_rsvd(m_bit),
      .metric()
  );

  // Synchronous reset/cancel; control also masks both handshakes immediately.
  // At acceptance edge N: products; N+1: sums; N+2: output becomes valid;
  // earliest output handshake N+3. All stages share any stall cycles.
  always @(posedge clk) begin
    if (control) begin
      primed <= 1'b0;
      discontinuities <= 32'd0;
      prev_i <= 16'sd0;
      prev_q <= 16'sd0;
      prev_sample <= 64'd0;
      segment_first <= 1'b1;
      product_valid <= 1'b0;
      sum_valid <= 1'b0;
      decision_valid <= 1'b0;
      product_sample <= 64'd0;
      sum_sample <= 64'd0;
      product_first <= 1'b0;
      sum_first <= 1'b0;
      m_sample <= 64'd0;
      m_discontinuity <= 1'b0;
      raw_i1 <= 0;
      raw_q1 <= 0;
      raw_i2 <= 0;
      raw_q2 <= 0;
      history_count <= 0;
    end else if (advance) begin
      decision_valid <= sum_valid;
      if (sum_valid) begin
        m_sample <= sum_sample;
        m_discontinuity <= sum_first;
      end
      sum_valid <= product_valid;
      if (product_valid) begin
        sum_sample <= product_sample;
        sum_first  <= product_first;
      end
      product_valid <= s_valid && contiguous && (!IQ_SMOOTH || history_count == 3);
      if (s_valid) begin
        // Only accepted samples can update history. A gap sample primes
        // the new segment, without multiplying against the old segment.
        prev_i <= current_i;
        prev_q <= current_q;
        raw_i1 <= s_i;
        raw_q1 <= s_q;
        raw_i2 <= raw_i1;
        raw_q2 <= raw_q1;
        prev_sample <= s_sample;
        primed <= 1'b1;
        if (contiguous) begin
          if (history_count != 3) history_count <= history_count + 1'b1;
          if (!IQ_SMOOTH || history_count == 3) begin
            product_sample <= IQ_SMOOTH ? prev_sample : s_sample;
            product_first  <= segment_first;
            segment_first  <= 1'b0;
          end
        end else begin
          history_count <= 1;
          segment_first <= 1'b1;
          if (primed && discontinuities != 32'hffffffff) discontinuities <= discontinuities + 32'd1;
        end
      end
    end
  end
endmodule
