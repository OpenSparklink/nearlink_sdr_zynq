// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_polar_sc;
  reg clk = 0, rst = 1, start = 0, llr_valid = 0, frozen_one_11 = 0;
  reg [3:0] log_n;
  reg [10:0] k;
  reg signed [7:0] llr;
  wire busy, llr_ready, bit_valid, bit_out, done;
  sle_phy_polar_sc dut (.*);
  always #5 clk = ~clk;
  integer n, count, cycle = 0, last_llr, i;
  reg signed [7:0] samples[0:1023];
  reg expected[0:1023];
  string llr_file, expected_file;
  always @(posedge clk) cycle <= cycle + 1;
  initial begin
    if (!$value$plusargs(
            "LOG_N=%d", log_n
        ) || !$value$plusargs(
            "K=%d", k
        ) || !$value$plusargs(
            "LLR=%s", llr_file
        ) || !$value$plusargs(
            "EXPECTED=%s", expected_file
        ))
      $fatal(1, "missing test arguments");
    n = 1 << log_n;
    $readmemh(llr_file, samples, 0, n - 1);
    $readmemh(expected_file, expected, 0, k - 1);
    repeat (2) @(negedge clk);
    rst   = 0;
    start = 1;
    @(negedge clk);
    start = 0;
    for (i = 0; i < n; i = i + 1) begin
      if (i % 23 == 7) begin
        llr_valid = 0;
        @(negedge clk);
      end
      if (!llr_ready) $fatal(1, "not ready for bit %0d", i);
      llr_valid = 1;
      llr = samples[i];
      @(negedge clk);
    end
    last_llr = cycle;
    llr_valid = 0;
    count = 0;
    while (!done) begin
      @(negedge clk);
      if (bit_valid) begin
        if (count >= k || bit_out !== expected[count])
          $fatal(
              1,
              "N=%0d K=%0d decision %0d got %b expected %b",
              n,
              k,
              count,
              bit_out,
              expected[count]
          );
        count = count + 1;
      end
      if (cycle - last_llr > 8 * n) $fatal(1, "decode timeout");
    end
    if (count != k || !bit_valid || busy) $fatal(1, "done count/valid/busy mismatch");
    $display("PASS N=%0d K=%0d decode_clocks=%0d", n, k, cycle - last_llr);
    $finish;
  end
endmodule
