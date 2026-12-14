// SPDX-License-Identifier: AGPL-3.0-only
module tb_epoch_observer;
  reg l_clk = 0;
  always #5 l_clk = !l_clk;
  reg resetn, profile_supported, input_alignment_valid, sample_pair_valid, input_error;
  reg epoch_load, flush_req, isolated;
  reg [63:0] epoch_value, epoch_base;
  wire anchored, anchored_load, flush_ack, fault, epoch_valid;
  wire [7:0] fault_reason;
  wire [63:0] epoch, source_samples, anchored_base;

  sle_pl_io_epoch_observer dut (.*);

  task tick;
    @(posedge l_clk);
    #1;
  endtask

  task initialize(input [63:0] base);
    resetn = 0;
    {sample_pair_valid, input_error, flush_req, isolated, epoch_load} = 0;
    profile_supported = 1;
    input_alignment_valid = 1;
    tick();
    resetn = 1;
    epoch_load = 1;
    epoch_value = 64'h123400000007;
    epoch_base = base;
    #1;
    if (anchored_load !== 1) $fatal(1, "missing anchor load");
    tick();
    epoch_load = 0;
    if ({fault, epoch_valid, anchored} !== 3'b011 || epoch !== epoch_value ||
        anchored_base !== base || source_samples !== 0) $fatal(1, "anchor identity");
  endtask

  task expect_fault(input [7:0] reason, input [63:0] samples);
    tick();
    if ({fault, epoch_valid, anchored, flush_ack} !== 4'b1000 ||
        fault_reason !== reason || source_samples !== samples) $fatal(1, "expected fault %d", reason);
  endtask

  localparam [63:0] MAX64 = 64'hffffffffffffffff;
  initial begin
    initialize(64'd43);
    sample_pair_valid = 1;
    repeat (513) tick();
    if (source_samples !== 1026) $fatal(1, "sample count across block");
    tick();
    if (source_samples !== 1028) $fatal(1, "sample count after next pair");
    isolated = 1;
    flush_req = 1;
    tick();
    if ({flush_ack, anchored, epoch_valid, fault} !== 4'b1000 || source_samples !== 1028 ||
        epoch !== epoch_value || anchored_base !== 43) $fatal(1, "flush identity");
    flush_req = 0;
    sample_pair_valid = 0;
    tick();
    if (flush_ack !== 0) $fatal(1, "flush acknowledgement remained high");
    epoch_load = 1;
    #1;
    if (anchored_load !== 0) $fatal(1, "accepted stale epoch");
    expect_fault(4, 1028);

    // Each parity admits one more packed word, then the reserved absolute ID faults.
    for (integer parity = 0; parity < 2; parity++) begin
      initialize(MAX64 - 3 + parity);
      sample_pair_valid = 1;
      tick();
      if (source_samples !== 2 || fault !== 0) $fatal(1, "last legal pair");
      expect_fault(2, 2);
    end
    initialize(0);
    dut.source_samples = MAX64 - 1023;
    sample_pair_valid = 1;
    expect_fault(3, MAX64 - 1023);
    initialize(0);
    flush_req = 1;
    expect_fault(5, 0);
    initialize(0);
    profile_supported = 0;
    input_error = 1;
    expect_fault(1, 0);
    initialize(0);
    input_alignment_valid = 0;
    expect_fault(2, 0);
    $display("PASS_EPOCH_OBSERVER");
    $finish;
  end
endmodule
