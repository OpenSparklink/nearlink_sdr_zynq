// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_control;
  reg cpuclk = 0, lclk = 0, clock_run = 1;
  always #5 cpuclk = ~cpuclk;
  integer source_half = 7;
  always #(source_half) if (clock_run) lclk = ~lclk;
  reg psresetn = 0, raw_reset = 0;
  reg [3:0] mask = 3;
  reg fir = 0, vi = 0, vq = 0;
  reg [15:0] adc_id = 0;
  reg flow = 0, flow_phase = 0;
  integer stimulus = 0;
  // Independent physical input source: fixed CMOS 2R2T/FIR-bypass cadence.
  // Modes deliberately corrupt only the external stimulus, never DUT counters.
  always @(negedge lclk) begin
    if (!flow) begin
      vi = 0;
      vq = 0;
      flow_phase = 0;
    end else begin
      flow_phase = ~flow_phase;
      vi = (stimulus == 1) ? 1'b1 : (stimulus == 2) ? 1'b0 : flow_phase;
      vq = (stimulus == 3) ? 1'b0 : vi;
      if (vi && vq) adc_id = adc_id + 1'b1;
    end
  end
  reg [13:0] awaddr = 0, araddr = 0;
  reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  reg [31:0] wdata = 0;
  reg [ 3:0] wstrb = 15;
  wire awready, wready, bvalid, arready, rvalid;
  wire [1:0] bresp, rresp;
  wire [31:0] rdata;
  wire irq;
  sle_pl_io_rx_control #(
      .RETAINED_IO_ONLY(1)
  ) dut (
      .s_axi_aclk(cpuclk),
      .s_axi_aresetn(psresetn),
      .s_axi_awaddr(awaddr[11:0]),
      .s_axi_awvalid(awvalid),
      .s_axi_awready(awready),
      .s_axi_wdata(wdata),
      .s_axi_wstrb(wstrb),
      .s_axi_wvalid(wvalid),
      .s_axi_wready(wready),
      .s_axi_bresp(bresp),
      .s_axi_bvalid(bvalid),
      .s_axi_bready(bready),
      .s_axi_araddr(araddr[11:0]),
      .s_axi_arvalid(arvalid),
      .s_axi_arready(arready),
      .s_axi_rdata(rdata),
      .s_axi_rresp(rresp),
      .s_axi_rvalid(rvalid),
      .s_axi_rready(rready),
      .irq(irq),
      .l_clk(lclk),
      .raw_adc_reset(raw_reset),
      .actual_enable_mask(mask),
      .fir_active(fir),
      .valid_i(vi),
      .valid_q(vq),
      .data_i(adc_id),
      .data_q(16'h8000 | adc_id)
  );
  integer errors = 0, checks = 0, cases = 0, seq = 0;
  reg [31:0] rv;
  localparam [31:0] CAPABILITIES = 32'h00010006;
  reg [1:0] resp;
  reg [63:0] obs_pairs_before, obs_clocks_before, obs_pairs_snap, obs_clocks_snap;
  reg [5:0] obs_flags_snap;
  reg obs_snapshot_check = 0;
  // Independent check of the defined pre-edge mailbox sampling boundary.
  always @(posedge lclk)
    if (obs_snapshot_check && dut.state_src == 9) begin
      obs_pairs_snap  = dut.observation_pairs_src;
      obs_clocks_snap = dut.observation_clocks_src;
      obs_flags_snap  = dut.observation_flags_src;
      #1;
      check(dut.snapshot_src[447:384] === obs_pairs_snap, "snapshot excludes DONE-edge pair");
      check(dut.snapshot_src[511:448] === obs_clocks_snap, "snapshot excludes DONE-edge clock");
      check(dut.snapshot_src[543:512] === {26'd0, obs_flags_snap},
            "snapshot flags same pre-edge boundary");
    end
  task automatic check(input bit okay, input string label);
    checks++;
    if (!okay) begin
      errors++;
      $display("FAIL %s", label);
    end
  endtask
  task automatic tick(input integer n);
    repeat (n) begin
      @(posedge lclk);
      #1;
    end
    @(negedge lclk);
    #1;
  endtask
  task automatic write_reg(input [13:0] a, input [31:0] d, input integer skew, input [3:0] strb,
                           input [1:0] want);
    integer n;
    reg [1:0] saved;
    begin
      @(negedge cpuclk);
      awaddr = a;
      wdata  = d;
      wstrb  = strb;
      bready = 0;
      if (skew >= 0) begin
        awvalid = 1;
        do @(posedge cpuclk); while (!awready);
        @(negedge cpuclk);
        awvalid = 0;
        repeat (skew) @(negedge cpuclk);
        wvalid = 1;
        do @(posedge cpuclk); while (!wready);
        @(negedge cpuclk);
        wvalid = 0;
      end else begin
        wvalid = 1;
        do @(posedge cpuclk); while (!wready);
        @(negedge cpuclk);
        wvalid = 0;
        repeat (-skew) @(negedge cpuclk);
        awvalid = 1;
        do @(posedge cpuclk); while (!awready);
        @(negedge cpuclk);
        awvalid = 0;
      end
      n = 0;
      while (!bvalid && n < 100) begin
        @(negedge cpuclk);
        n++;
      end
      check(bvalid, "AXIL write completes independent AW W");
      saved = bresp;
      repeat (3) begin
        @(negedge cpuclk);
        check(bvalid && bresp == saved, "AXIL BRESP stall stable");
      end
      check(saved == want, $sformatf("AXIL BRESP addr=%h got=%0d want=%0d", a, saved, want));
      bready = 1;
      @(negedge cpuclk);
      bready = 0;
    end
  endtask
  task automatic read_reg(input [13:0] a, output [31:0] d, input [1:0] want = 0);
    reg [31:0] saved;
    begin
      @(negedge cpuclk);
      araddr  = a;
      arvalid = 1;
      rready  = 0;
      do @(posedge cpuclk); while (!arready);
      @(negedge cpuclk);
      arvalid = 0;
      while (!rvalid) @(negedge cpuclk);
      saved = rdata;
      check(rresp == want, "AXIL read expected response");
      repeat (2) begin
        @(negedge cpuclk);
        check(rvalid && rdata == saved, $sformatf(
              "AXIL RDATA stall stable addr=%h saved=%h got=%h", a, saved, rdata));
      end
      d = saved;
      rready = 1;
      @(negedge cpuclk);
      rready = 0;
    end
  endtask
  task automatic command(input integer op, input integer expected);
    integer n;
    reg [31:0] ack;
    begin
      seq++;
      write_reg(12'h010, (seq << 8) | op, seq % 2 ? 2 : -2, 15, 0);
      n  = 0;
      rv = 1;
      while (rv[0] && n < 200) begin
        read_reg(12'h008, rv);
        n++;
      end
      check(!rv[0], "mailbox eventually ACK with active lclk");
      read_reg(12'h00c, ack);
      check(ack == ((seq << 8) | expected), "sequence and command result ACK");
    end
  endtask
  task automatic set_epoch(input [63:0] epoch);
    write_reg(12'h014, epoch[31:0], 1, 15, 0);
    write_reg(12'h018, epoch[63:32], -1, 15, 0);
  endtask
  task automatic init_epoch(input [63:0] epoch);
    begin
      write_reg(12'h01c, 1, 1, 15, 0);
      set_epoch(epoch);
      flow = 1;
      command(1, 0);
      read_reg(12'h028, rv);
      check(rv == epoch[31:0], "atomic epoch low");
      read_reg(12'h02c, rv);
      check(rv == epoch[63:32], "atomic epoch high");
      read_reg(12'h020, rv);
      check(rv[6:0] == 7'b1110010, "INIT anchored disabled epochvalid profile aligned");
    end
  endtask
  task automatic stop_flush;
    begin
      command(2, 0);
      write_reg(12'h01c, 1, 1, 15, 0);
      command(3, 0);
      check(!dut.source_epoch_valid, "authorized FLUSH clears ownership");
    end
  endtask
  task automatic cold;
    begin
      @(negedge cpuclk);
      psresetn = 0;
      flow = 0;
      stimulus = 0;
      flow_phase = 0;
      vi = 0;
      vq = 0;
      mask = 3;
      fir = 0;
      raw_reset = 0;
      seq = 0;
      repeat (5) @(negedge cpuclk);
      psresetn = 1;
      tick(8);
    end
  endtask
  initial begin
    cold;
    check(irq === 1'b0, "reset deasserts HC IRQ");
    read_reg('h084, rv);
    check(rv === 0, "HC IRQ status resets clear");
    read_reg('h088, rv);
    check(rv === 0, "HC IRQ mask resets clear");
    read_reg(0, rv);
    check(rv == 32'h48304331, "probe ID");
    read_reg(4, rv);
    check(rv == 32'h0001000c, "frame/health ABI");
    read_reg(8, rv);
    check(rv == CAPABILITIES, "capture-free PHY capabilities");
    write_reg(8, 32'hffffffff, 1, 15, 2);
    read_reg(8, rv);
    check(rv == CAPABILITIES, "capabilities are read-only");
    write_reg(12'h010, (1 << 8) | 4, 1, 15, 2);
    read_reg(12'h00c, rv);
    check(rv === 0 && !dut.busy_cpu, "rejected command 4 cannot claim a sequence");
    read_reg(12'h070, rv);
    check(rv == 1024, "hardware heartbeat deadline");
    read_reg(12'h06c, rv);
    check(rv == 0, "health startup clear");
    write_reg(12'h074, 1, 1, 15, 2);
    write_reg(12'h074, 0, 1, 15, 2);
    cases++;
    // Real INIT reaches WAIT_ANCHOR with active clocks and no pair. Bound
    // expiration returns SOURCE_FAULT, not fabricated anchor or software ACK.
    write_reg(12'h01c, 1, 1, 15, 0);
    set_epoch(90);
    seq++;
    write_reg(12'h010, (seq << 8) | 1, 1, 15, 0);
    wait (dut.state_src == 11);
    read_reg(12'h008, rv);
    check(rv == (CAPABILITIES | 1), "WAIT_ANCHOR initially busy without pair");
    write_reg(12'h010, ((seq + 1) << 8) | 2, 1, 15, 2);
    write_reg('h088, 'hffffffff, 0, 15, 0);
    read_reg('h088, rv);
    check(rv === 1 && dut.busy_cpu, "HC IRQ mask updates while busy");
    write_reg('h08c, 1, 0, 15, 0);
    check(dut.busy_cpu && irq === 1'b0, "HC W1C succeeds while busy");
    wait (dut.ack_sync_cpu[0] != dut.ack_seen_cpu);
    fork
      write_reg('h08c, 1, 0, 15, 0);
      wait (dut.ack_capture_cpu && dut.aw_hold_cpu && dut.w_hold_cpu);
    join
    read_reg('h084, rv);
    check(rv === 1 && irq === 1'b1, "HC completion wins over simultaneous W1C");
    read_reg('h08c, rv);
    check(rv === 1, "HC W1C readback mirrors status");
    write_reg('h08c, 1, 0, 15, 0);
    read_reg('h084, rv);
    check(rv === 0 && irq === 1'b0, "HC W1C clears completion and IRQ");
    tick(80);
    read_reg(12'h008, rv);
    check(rv == CAPABILITIES, "anchor bound completes failed INIT");
    read_reg(12'h00c, rv);
    check(rv == ((seq << 8) | 4), "anchor timeout returns SOURCE_FAULT");
    read_reg(12'h06c, rv);
    check(rv[4] && rv[7] && !rv[2] && !rv[3], "anchor timeout independent of healthy clock");
    check(!dut.source_anchored && !dut.source_epoch_valid, "anchor timeout creates no epoch");
    cases++;
    // The 64th WAIT_ANCHOR edge accepts a legal pair before timeout.
    cold;
    write_reg(12'h01c, 1, 1, 15, 0);
    set_epoch(91);
    seq++;
    write_reg(12'h010, (seq << 8) | 1, 1, 15, 0);
    wait (dut.state_src == 11 && dut.anchor_age_src == 63);
    flow = 1;
    rv   = 1;
    while (rv[0]) read_reg(12'h008, rv);
    read_reg(12'h00c, rv);
    check(rv == (seq << 8), "legal pair on 64th edge wins over anchor timeout");
    check(dut.source_anchored && !dut.anchor_timeout_src, "boundary anchor succeeds");
    cases++;
    // Held probes stay observable even when a free-running per-source toggle
    // would alias at integer CPU/source ratios. CPU/source clocks remain real.
    for (integer ratio = 0; ratio < 3; ratio++) begin
      cold;
      source_half = (ratio == 0) ? 1 : (ratio == 1) ? 5 : 11;
      init_epoch(95 + ratio);
      repeat (1300) @(negedge cpuclk);
      read_reg(12'h06c, rv);
      check(rv[0] && (rv & 32'h9c) == 0, "held heartbeat has no integer-ratio alias");
      stop_flush;
      source_half = 7;
      cases++;
    end
    // STOP leaves cadence/clock monitoring armed and identity active.
    for (integer good = 0; good < 2; good++) begin
      cold;
      if (good == 1) begin
        @(negedge lclk);
        dut.observation_pairs_src = 64'h12345678fffffe00;
      end
      init_epoch(100 + good);
      tick(103);
      command(2, 0);
      tick(32);
      check(!dut.source_fault && dut.source_anchored, "healthy STOP retains observation epoch");
      obs_pairs_before = dut.source_samples;
      tick(300);
      check(dut.source_samples > obs_pairs_before && !dut.source_fault,
            "stopped cadence still advances");
      read_reg(12'h06c, rv);
      check(rv[0] && (rv & 32'hfc) == 0, "live health good after STOP");
      stop_flush;
      read_reg(12'h06c, rv);
      check(!rv[0] && (rv & 32'hfc) == 0, "normal FLUSH disarms without fault");
      cases++;
    end
    // Early, missing and mismatched pairs after STOP all fault.
    for (integer bad = 1; bad <= 3; bad++) begin
      cold;
      init_epoch(200 + bad);
      stimulus = bad;
      tick(10);
      read_reg(12'h06c, rv);
      check(rv[7] && !dut.source_anchored, "stopped bad cadence invalidates epoch");
      if (bad < 3) check(rv[3], "early or absent pair reports CADENCE_FAULT");
      check(!rv[2], "source cadence fault is not clock timeout");
      cases++;
    end
    // Stop l_clk. CPU reads are live and
    // the existing source mailbox cannot fabricate completion while stopped.
    cold;
    init_epoch(300);
    command(2, 0);
    write_reg('h088, 1, 0, 15, 0);
    check(irq === 1'b1, "HC unmask exposes latched completion");
    @(negedge lclk);
    clock_run = 0;
    seq++;
    write_reg(12'h010, (seq << 8) | 5, 1, 15, 0);
    read_reg('h084, rv);
    check(rv === 0 && irq === 1'b0, "new HC command clears prior completion");
    repeat (1200) @(negedge cpuclk);
    read_reg(12'h06c, rv);
    check(rv[2] && rv[0], "CPU reports clock timeout without source ACK");
    read_reg(12'h008, rv);
    check(rv == (CAPABILITIES | 1), "stopped source mailbox remains busy");
    clock_run = 1;
    tick(12);
    check(dut.source_fault && !dut.source_epoch_valid, "resumed source invalidates the epoch");
    read_reg(12'h06c, rv);
    check(rv[2] && rv[7], "late heartbeat cannot erase timeout");
    cases++;
    // Prime only the timer boundary to test the exact priority when a real
    // held-probe echo matches on the deadline; no request/echo is fabricated.
    cold;
    init_epoch(350);
    command(2, 0);
    wait (dut.probe_pending_cpu && dut.probe_echo_cpu == dut.probe_req_cpu);
    @(negedge cpuclk);
    dut.probe_age_cpu = 1023;
    @(posedge cpuclk);
    #1;
    check(dut.clock_timeout_cpu, "deadline wins over matching real echo on same edge");
    tick(12);
    check(dut.source_fault && !dut.source_epoch_valid, "deadline fault invalidates the epoch");
    cases++;
    // Reaching the saturated count invalidates absolute time immediately.
    // The sticky overflow flag requires one more actual input pair.
    cold;
    dut.observation_pairs_src = 64'hfffffffffffffffe;
    flow = 1;
    wait (dut.observation_pair);
    @(posedge lclk);
    #1;
    check(
        (&dut.observation_pairs_src) && dut.observation_full_src &&
          !dut.rx_absolute_valid_src && !dut.observation_flags_src[4],
        "last observation pair");
    tick(2);
    check((&dut.observation_pairs_src) && dut.observation_flags_src[4], "observation overflow");
    cases++;
    $display("SUMMARY cases=%0d checks=%0d errors=%0d", cases, checks, errors);
    if (errors) $fatal(1, "control scoreboard failed");
    $finish;
  end
  initial begin
    #3000000;
    $fatal(1, "global timeout");
  end
endmodule
