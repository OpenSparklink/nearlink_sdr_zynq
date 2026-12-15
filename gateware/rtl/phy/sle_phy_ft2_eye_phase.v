// SPDX-License-Identifier: AGPL-3.0-only
// Rolling 32-symbol energy at each of the 16 ADC phases. A phase is updated
// once per symbol. The 512-sample history needs no reset; entries are only
// subtracted after every location has been overwritten in this acquisition.
module sle_phy_ft2_eye_phase (
    input wire clk,
    clear,
    valid,
    input wire signed [15:0] i_sample,
    q_sample,
    input wire [3:0] phase,
    input wire [2:0] center_phase,
    output wire signed [1:0] adjust
);
  reg [3:0] valid_pipe;
  reg [3:0] phase1, phase2, phase3, phase4;
  reg signed [23:0] i2, q2;
  reg [23:0] power2, power3, old3;
  reg [8:0] position;
  reg full, subtract3;
  (* ram_style="block" *) reg [23:0] history[0:511];
  reg signed [24:0] delta4;
  // Accepted raw samples advance by one phase. At phase p, the most
  // recent energies are p-1, p-2 and p-3. The feedback tap is p-16.
  // Only valid samples shift; the first turn masks stale SRL contents.
  reg [28:0] recent, middle, oldest;
  reg [28:0] history_tail[0:12];
  reg [4:0] warm;
  wire [28:0] prior_energy = warm[4] ? history_tail[12] : 29'd0;
  wire [28:0] next_energy = prior_energy + {{4{delta4[24]}}, delta4};
  integer tap;
  always @(posedge clk) begin
    if (valid_pipe[3]) begin
      history_tail[0] <= oldest;
      for (tap = 1; tap < 13; tap = tap + 1) history_tail[tap] <= history_tail[tap-1];
    end
    if (clear) begin
      warm   <= 0;
      recent <= 0;
      middle <= 0;
      oldest <= 0;
    end else if (valid_pipe[3]) begin
      if (!warm[4]) warm <= warm + 1'b1;
      recent <= next_energy;
      middle <= recent;
      oldest <= middle;
    end
  end
  reg [1:0] corrections[0:7];
  reg [28:0] left, center, right;
  reg [2:0] compare_phase;
  reg compare_valid;
  assign adjust = corrections[center_phase];
  integer k;
  always @(posedge clk) begin
    i2 <= $signed(i_sample[15:4]) * $signed(i_sample[15:4]);
    q2 <= $signed(q_sample[15:4]) * $signed(q_sample[15:4]);
    power2 <= $unsigned(i2) + $unsigned(q2);
    phase1 <= phase;
    phase2 <= phase1;
    phase3 <= phase2;
    phase4 <= phase3;
    if (valid_pipe[1]) begin
      history[position] <= power2;
      old3 <= history[position];
      power3 <= power2;
      subtract3 <= full;
    end
    delta4 <= $signed({1'b0, power3}) - (subtract3 ? $signed({1'b0, old3}) : 25'sd0);
    if (clear) begin
      position <= 0;
      full <= 0;
      valid_pipe <= 0;
      compare_valid <= 0;
      for (k = 0; k < 8; k = k + 1) corrections[k] <= 0;
    end else begin
      valid_pipe <= {valid_pipe[2:0], valid};
      if (valid_pipe[1]) begin
        position <= position + 1'b1;
        if (&position) full <= 1;
      end
      // Read all three accumulators after their common symbol has landed.
      compare_valid <= valid_pipe[3] && !phase4[0];
      if (valid_pipe[3] && !phase4[0]) begin
        center <= middle;
        left <= oldest;
        right <= recent;
        compare_phase <= phase4[3:1] - 1'b1;
      end
      if (compare_valid) begin
        if (left > center && left > right) corrections[compare_phase] <= -2'sd1;
        else if (right > center && right > left) corrections[compare_phase] <= 2'sd1;
        else corrections[compare_phase] <= 0;
      end
    end
  end
endmodule
