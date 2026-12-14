// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps

module tb_io_fastlock;
  reg cpu_clk = 0, source_clk = 0;
  always #6 cpu_clk = !cpu_clk;
  always #11 source_clk = !source_clk;

  reg cpu_resetn = 0, source_resetn = 0;
  reg write = 0, stop = 0, idle = 1, time_valid = 1;
  reg  [ 3:0] write_word = 0;
  reg  [ 3:0] read_word = 1;
  reg  [31:0] write_data = 0;
  wire [31:0] read_data;
  reg  [63:0] now_src = 64'hfffffe00;
  wire quiet, pending, ready, owned, select_owned;
  wire [2:0] select_slot;
  always @(posedge source_clk) if (source_resetn) now_src <= now_src + 1'b1;

  sle_io_fastlock dut (
      .cpu_clk(cpu_clk),
      .cpu_resetn(cpu_resetn),
      .source_clk(source_clk),
      .source_resetn(source_resetn),
      .write(write),
      .write_word(write_word),
      .read_word(read_word),
      .write_data(write_data),
      .read_data(read_data),
      .arm_allowed_cpu(1'b1),
      .stop_cpu(stop),
      .quiet_cpu(quiet),
      .pending_cpu(pending),
      .ready_cpu(ready),
      .owned_cpu(owned),
      .now_src(now_src),
      .time_valid_src(time_valid),
      .idle_src(idle),
      .select_owned_src(select_owned),
      .select_slot_src(select_slot)
  );

  task automatic put(input [3:0] word, input [31:0] data);
    @(negedge cpu_clk);
    write_word = word;
    write_data = data;
    write = 1;
    @(negedge cpu_clk);
    write = 0;
  endtask

  task automatic stage(input [2:0] slot, input [63:0] at, input [31:0] token);
    reg [63:0] guard_end;
    guard_end = at + 16000;
    put(3, {29'd0, slot});
    put(4, at[31:0]);
    put(5, at[63:32]);
    put(6, guard_end[31:0]);
    put(7, guard_end[63:32]);
    put(8, token);
  endtask

  task automatic arm(input [2:0] slot, input [63:0] at, input [31:0] token);
    stage(slot, at, token);
    put(2, 1);
    if (!pending) $fatal(1, "expected queued plan");
  endtask

  task automatic receipt(input [2:0] state, input bit started);
    wait (!pending);
    @(negedge cpu_clk);
    read_word = 1;
    #1;
    if (read_data[3:0] != {started, state}) $fatal(1, "receipt status: %h", read_data);
  endtask

  task automatic check_times(input [63:0] start_sample, ready_sample);
    reg [127:0] times;
    for (integer i = 0; i < 4; i++) begin
      read_word = 4'(9 + i);
      #1;
      times[i*32+:32] = read_data;
    end
    if (times !== {ready_sample, start_sample})
      $fatal(1, "wrong Fastlock times: start=%h ready=%h", times[63:0], times[127:64]);
  endtask

  reg [63:0] at;
  initial begin
    repeat (5) @(negedge cpu_clk);
    cpu_resetn = 1;
    source_resetn = 1;
    at = 64'h100000010;
    arm(1, at, 1);
    wait (select_owned);
    @(negedge source_clk);
    if (!select_slot || now_src != at + 1 || ready) $fatal(1, "wrong trigger sample");
    receipt(2, 1);
    if (now_src < at + 16000 || !ready || !owned) $fatal(1, "guard elapsed early");
    read_word = 8;
    #1;
    if (read_data != 1) $fatal(1, "wrong token");
    read_word = 10;
    #1;
    if (read_data != 1) $fatal(1, "lost high word at wrap");
    put(2, 3);
    if (ready || !owned) $fatal(1, "ACK unexpectedly released pins");

    arm(0, now_src + 512, 2);
    put(2, 2);
    receipt(4, 0);
    check_times(0, 0);
    if (!select_slot) $fatal(1, "canceled hop changed pins");
    put(2, 3);

    idle = 0;
    arm(0, now_src + 100, 3);
    receipt(3, 0);
    check_times(0, 0);
    if (!select_slot) $fatal(1, "late hop changed pins");
    put(2, 3);
    idle = 1;

    arm(0, now_src + 512, 4);
    stop = 1;
    receipt(4, 0);
    wait (quiet);
    if (owned || select_owned || !select_slot) $fatal(1, "STOP did not give pins back");
    put(2, 3);
    stop = 0;
    at   = now_src + 512;
    for (integer i = 0; i < 8; i++) begin
      stage(3'(i), at + 17000 * i, 32'(i + 5));
      put(2, 4);
    end
    if (pending || select_owned) $fatal(1, "staged batch became visible");
    put(2, 5);
    // Let the full batch execute without reading or acknowledging its receipts.
    for (integer i = 0; i < 8; i++) begin
      wait (now_src == at + 17000 * i + 1);
      @(negedge source_clk);
      if (!select_owned || select_slot != 3'(i)) $fatal(1, "batch slot %d", i);
      if (i == 0) begin
        wait (ready);
        if (now_src >= at + 17000) $fatal(1, "the next pending hop blocked the current event");
      end
    end
    wait (now_src == at + 17000 * 8);
    if (ready) $fatal(1, "an old receipt authorized the wrong selected slot");
    for (integer i = 0; i < 8; i++) begin
      receipt(2, 1);
      check_times(at + 17000 * i, at + 17000 * i + 16000);
      read_word = 8;
      #1;
      if (read_data != 32'(i + 5)) $fatal(1, "receipt was overwritten");
      put(2, 3);
    end
    // A bad last entry must not publish any of the preceding tentative entries.
    at = now_src + 512;
    stage(5, at, 13);
    put(2, 4);
    stage(4, at + 17000, 0);
    put(2, 4);
    put(2, 5);
    if (pending || select_slot != 7) $fatal(1, "partial batch escaped");
    put(2, 6);
    stage(1, 64'hffffffffffffff00, 14);
    put(2, 1);
    receipt(6, 0);  // The guard would wrap the absolute clock.
    put(2, 6);
    @(negedge source_clk);
    now_src = 64'h1fffffe00;
    at = now_src + 256;
    stage(1, at, 15);
    put(6, at[31:0] + 15999);
    put(2, 1);
    receipt(6, 0);
    arm(1, at, 16);
    receipt(2, 1);
    check_times(at, at + 16000);  // The guard crosses the low word boundary.
    put(2, 3);
    at = now_src + 256;
    arm(2, at, 17);
    wait (select_slot == 2);
    @(negedge source_clk);
    time_valid = 0;
    receipt(5, 1);
    check_times(at, 0);  // A fault during settling reports only the actual start.
    $display(
        "PASS Fastlock: guarded sample trigger, 8-entry batch, ordered receipts, failed atomic commit, cancel and STOP");
    $finish;
  end

  initial begin
    #5000000;
    $fatal(1, "Fastlock test timed out");
  end
endmodule
