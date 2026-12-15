// SPDX-License-Identifier: AGPL-3.0-only
integer input_fd, got, ii, qq, feed_index = 0, current_index = 0;
reg feed = 0, word_active = 0;
string input_name;
always @(negedge lclk) begin
  phase = ~phase;
  vi = phase;
  vq = phase;
  word_active = 0;
  if (phase) begin
    if (feed) begin
      got = $fscanf(input_fd, "%d %d\n", ii, qq);
      if (got == 2) begin
        di = ii;
        dq = qq;
        current_index = feed_index;
        feed_index = feed_index + 1;
        word_active = 1;
      end else begin
        if (got != -1) $fatal(1, "bad IQ input");
        feed = 0;
        di   = 0;
        dq   = 0;
      end
    end else begin
      di = 0;
      dq = 0;
    end
  end
end
integer seq = 0, checks = 0, cycles = 0, n;
reg [31:0] value, ack;
task check(input bit okay, input string why);
  begin
    checks = checks + 1;
    if (okay !== 1'b1) $fatal(1, "%s", why);
  end
endtask
task wr(input [11:0] addr, input [31:0] data, input [1:0] expected);
  begin
    @(negedge cpuclk);
    awaddr  = addr;
    wdata   = data;
    awvalid = 1;
    wvalid  = 0;
    bready  = 0;
    do @(posedge cpuclk); while (!awready);
    @(negedge cpuclk);
    awvalid = 0;
    wvalid  = 1;
    do @(posedge cpuclk); while (!wready);
    @(negedge cpuclk);
    wvalid = 0;
    while (!bvalid) @(negedge cpuclk);
    check(bresp == expected, "write response");
    bready = 1;
    @(negedge cpuclk);
    bready = 0;
  end
endtask
task rd(input [11:0] addr, output [31:0] data, input [1:0] expected = 0);
  begin
    @(negedge cpuclk);
    araddr  = addr;
    arvalid = 1;
    rready  = 0;
    do @(posedge cpuclk); while (!arready);
    @(negedge cpuclk);
    arvalid = 0;
    while (!rvalid) @(negedge cpuclk);
    check(rresp == expected, $sformatf("read response at %03x", addr));
    data = rdata;
    repeat (2) begin
      @(negedge cpuclk);
      check(rvalid && rdata == data && rresp == expected, "held read response");
    end
    rready = 1;
    @(negedge cpuclk);
    rready = 0;
  end
endtask
task cmd(input integer op, input integer result);
  reg previous_owner;
  begin
    previous_owner = dut.owner_epoch_valid_cpu;
    seq = seq + 1;
    wr(12'h010, (seq << 8) | op, 0);
    if (op == 1 || op == 2 || op == 3)
      check(!dut.owner_epoch_valid_cpu, "ownership-changing command revokes TX while pending");
    if (op == 7 && previous_owner)
      check(dut.owner_epoch_valid_cpu, "ordinary PHY_READ does not revoke TX ownership");
    value = 1;
    n = 0;
    while (value[0] && n < 30000) begin
      rd(8, value);
      n = n + 1;
    end
    check(!value[0], "command completed");
    rd(12, ack);
    check(ack == ((seq << 8) | result), "matching ACK/result");
  end
endtask
task waveform(input integer settle_cycles);
  begin
    input_fd = $fopen(input_name, "r");
    if (!input_fd) $fatal(1, "open IQ");
    feed_index = 0;
    feed = 1;
    while (feed) @(negedge cpuclk);
    $fclose(input_fd);
    repeat (settle_cycles) @(negedge lclk);
  end
endtask
