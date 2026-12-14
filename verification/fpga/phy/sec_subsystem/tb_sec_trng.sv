// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_sec_trng;
  reg clk = 0;
  always #6 clk = !clk;
  reg reset_n = 0, scrub_req = 0, test_bit_valid = 0, test_bit = 0, entropy_ready = 0;
  wire entropy_valid, entropy_fault;
  wire  [255:0] entropy_word;
  logic [ 31:0] prng = 32'h149cb721;

  sle_sec_trng #(.SYNTH_RO(0)) dut (.*);

  task tick;
    @(posedge clk);
    @(negedge clk);
  endtask

  task send_bit(input bit value);
    test_bit_valid = 1;
    test_bit = value;
    tick();
  endtask

  function automatic bit random_bit();
    prng ^= prng << 13;
    prng ^= prng >> 17;
    prng ^= prng << 5;
    return prng[0];
  endfunction

  task reset;
    reset_n = 0;
    test_bit_valid = 0;
    repeat (2) tick();
    if ({entropy_fault, entropy_valid, entropy_word} !== 0) $fatal(1, "reset failed");
    reset_n = 1;
  endtask

  task startup;
    repeat (1024) begin
      send_bit(random_bit());
      if ({entropy_fault, entropy_valid, entropy_word} !== 0)
        $fatal(1, "startup exposed samples or rejected the reference stream");
    end
  endtask

  task collect(output logic [255:0] expected);
    bit first_sample, second_sample;
    expected = 0;
    for (int emitted = 0; emitted < 256;) begin
      first_sample  = random_bit();
      second_sample = random_bit();
      send_bit(first_sample);
      send_bit(second_sample);
      if (first_sample != second_sample) begin
        expected = {expected[254:0], first_sample};
        emitted++;
      end
      if (entropy_fault !== 0 || entropy_valid !== (emitted == 256))
        $fatal(1, "invalid collector state after %0d bits", emitted);
    end
    if (entropy_word !== expected) $fatal(1, "wrong conditioned entropy word");
  endtask

  task scrub;
    scrub_req = 1;
    tick();
    if ({entropy_valid, entropy_word, dut.bit_index, dut.have_first, dut.first_bit} !== 0)
      $fatal(1, "scrub left pending entropy");
    scrub_req = 0;
  endtask

  task check_stuck(input bit value);
    reset();
    repeat (39) begin
      send_bit(value);
      if ({entropy_fault, entropy_valid} !== 0) $fatal(1, "early RCT failure");
    end
    test_bit_valid = 0;
    repeat (4) tick();
    if (entropy_fault !== 0) $fatal(1, "RCT counted invalid cycles");
    send_bit(value);
    if ({entropy_fault, entropy_valid} !== 2'b10) $fatal(1, "RCT missed stuck-at-%0b", value);
    scrub();
    if (entropy_fault !== 1) $fatal(1, "scrub cleared the latched fault");
  endtask

  logic [255:0] expected, first_word;
  initial begin
    @(negedge clk);
    reset();
    startup();
    collect(first_word);
    repeat (16) begin
      send_bit(random_bit());
      if (entropy_valid !== 1 || entropy_word !== first_word)
        $fatal(1, "word changed under backpressure");
    end
    entropy_ready = 1;
    tick();
    entropy_ready = 0;
    if ({entropy_valid, entropy_word} !== 0) $fatal(1, "handshake retained entropy");

    send_bit(1);
    send_bit(0);
    send_bit(1);
    if (entropy_word !== 256'd1 || dut.have_first !== 1) $fatal(1, "missing partial entropy");
    scrub();
    collect(expected);
    if (expected == first_word) $fatal(1, "successive words repeated");
    scrub();
    $display("PASS startup, Von Neumann collection, 256-bit handshake and scrub");

    check_stuck(0);
    check_stuck(1);
    $display("PASS stuck-at-zero and stuck-at-one RCT, fault latch and scrub");

    for (int polarity = 0; polarity < 2; polarity++) begin
      reset();
      for (int i = 0; i < 511; i++) begin
        send_bit((i % 10 != 0) ^ polarity[0]);
        if ({entropy_fault, entropy_valid} !== 0) $fatal(1, "early APT failure");
      end
      send_bit(!polarity[0]);
      if ({entropy_fault, entropy_valid} !== 2'b10) $fatal(1, "APT missed biased startup samples");
    end

    reset();
    startup();
    collect(expected);
    // Hold the word while feeding a full biased window, with no long runs.
    for (int i = 0; i < 1024 && !entropy_fault; i++) send_bit(i % 10 != 0);
    if ({entropy_fault, entropy_valid, entropy_word} !== {1'b1, 257'b0})
      $fatal(1, "continuous APT did not discard a pending word");
    $display("PASS startup and continuous APT with output backpressure");
    $finish;
  end

  initial #200000 $fatal(1, "timeout");
endmodule
