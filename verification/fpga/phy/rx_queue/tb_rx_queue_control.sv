// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_rx_queue_control #(
    parameter UNBOUND_RX = 0
);
  reg cpuclk = 0, lclk = 0;
  always #5 cpuclk = ~cpuclk;
  always #8.135 lclk = ~lclk;
  reg psresetn = 0, raw_reset = 0, fir = 0, vi = 0, vq = 0, phase = 0;
  reg [3:0] mask = 3;
  reg [15:0] di = 0, dq = 0;
  reg [11:0] awaddr = 0, araddr = 0;
  reg awvalid = 0, wvalid = 0, bready = 0, arvalid = 0, rready = 0;
  reg [31:0] wdata = 0;
  reg [ 3:0] wstrb = 15;
  wire awready, wready, bvalid, arready, rvalid;
  wire [1:0] bresp, rresp;
  wire [31:0] rdata;
  reg slot_request = 0, slot_index = 0, slot_read = 0;
  reg [2:0] slot_op = 0;
  reg [31:0] slot_generation = 0;
  reg [8:0] slot_addr = 0;
  wire slot_ack;
  wire [1:0] slot_code, slot_held;
  wire [31:0] slot_data, generation0, generation1;
  wire [767:0] slot_snapshot;
  wire slot_published, slot_published_index, slot_oldest;
  reg reserve_request = 0;
  reg [3:0] reserve_token = 1;
  reg [1:0] reserve_mask = 0, source_retire = 0;
  reg [31:0] observation_close = 0;
  wire reserve_ready, reserve_done;
  wire [3:0] credit_token;
  wire [1:0] credit_mask, reservation_ok, observation_valid;
  wire [15:0] capacity_drops;
  wire [127:0] observation0, observation1;
  sle_pl_io_rx_control #(
      .RX_RETAIN_SLOTS(1),
      .RETAINED_IO_ONLY(1),
      .MULTIRATE_LINK(1),
      .MULTIRATE_RX(UNBOUND_RX),
      .RX_LMAC(1),
      .RX_RESERVATIONS(1)
  ) dut (
      .s_axi_aclk(cpuclk),
      .s_axi_aresetn(psresetn),
      .s_axi_awaddr(awaddr),
      .s_axi_awvalid(awvalid),
      .s_axi_awready(awready),
      .s_axi_wdata(wdata),
      .s_axi_wstrb(wstrb),
      .s_axi_wvalid(wvalid),
      .s_axi_wready(wready),
      .s_axi_bresp(bresp),
      .s_axi_bvalid(bvalid),
      .s_axi_bready(bready),
      .s_axi_araddr(araddr),
      .s_axi_arvalid(arvalid),
      .s_axi_arready(arready),
      .s_axi_rdata(rdata),
      .s_axi_rresp(rresp),
      .s_axi_rvalid(rvalid),
      .s_axi_rready(rready),
      .l_clk(lclk),
      .raw_adc_reset(raw_reset),
      .actual_enable_mask(mask),
      .fir_active(fir),
      .valid_i(vi),
      .valid_q(vq),
      .data_i(di),
      .data_q(dq),
      .rx_slot_request_cpu(slot_request),
      .rx_slot_op_cpu(slot_op),
      .rx_slot_index_cpu(slot_index),
      .rx_slot_generation_cpu(slot_generation),
      .rx_slot_ack_cpu(slot_ack),
      .rx_slot_code_cpu(slot_code),
      .rx_slot_read_cpu(slot_read),
      .rx_slot_addr_cpu(slot_addr),
      .rx_slot_data_cpu(slot_data),
      .rx_slot_snapshot_cpu(slot_snapshot),
      .rx_slot_held_src(slot_held),
      .rx_slot_generation0_src(generation0),
      .rx_slot_generation1_src(generation1),
      .rx_slot_published_src(slot_published),
      .rx_slot_published_index_src(slot_published_index),
      .rx_slot_oldest_src(slot_oldest),
      .rx_fast_permit_cpu(1'b1),
      .rx_lmac_enable_src(1'b0),
      .rx_lmac_reset_src(1'b1),
      .rx_lmac_destroy_src(1'b0),
      .rx_lmac_install_src(1'b0),
      .rx_lmac_security_src(721'd0),
      .rx_reservation_enable_src(1'b1),
      .rx_reply_groups_drained_src(1'b1),
      .rx_reserve_request_src(reserve_request),
      .rx_reserve_token_src(reserve_token),
      .rx_reserve_mask_src(reserve_mask),
      .rx_reserve_ready_src(reserve_ready),
      .rx_reserve_done_src(reserve_done),
      .rx_credit_token_src(credit_token),
      .rx_credit_mask_src(credit_mask),
      .rx_reservation_ok_src(reservation_ok),
      .rx_observation_retire_src(source_retire),
      .rx_observation_token_src(reserve_token),
      .rx_observation_window_open_src(32'd0),
      .rx_observation_window_close_src(observation_close),
      .rx_failure_valid_src(1'b0),
      .rx_failure_crc_src(1'b0),
      .rx_failure_anchor_src(64'd0),
      .rx_failure_terminal_low_src(24'd0),
      .rx_failure_info_src(20'd0),
      .rx_capacity_drops_src(capacity_drops),
      .rx_observation_valid_src(observation_valid),
      .rx_observation0_src(observation0),
      .rx_observation1_src(observation1),
      .rx_freeze_src(1'b0),
      .rx_freeze_keep_window_src(1'b0),
      .rx_diag_hold_src(1'b0)
  );
  integer input_fd, got, ii, qq;
  reg feed = 0;
  string input_name;
  always @(negedge lclk) begin
    phase = ~phase;
    vi = phase;
    vq = phase;
    if (phase) begin
      if (feed) begin
        got = $fscanf(input_fd, "%d %d\n", ii, qq);
        if (got == 2) begin
          di = ii;
          dq = qq;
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
  always @(posedge cpuclk) begin
    cycles <= cycles + 1;
    if (cycles > 14000000) $fatal(1, "bounded timeout");
  end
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
    begin
      seq = seq + 1;
      wr(12'h010, (seq << 8) | op, 0);
      if (op == 1 || op == 2 || op == 3)
        check(!dut.owner_epoch_valid_cpu, "ownership-changing command revokes TX while pending");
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
  task waveform;
    begin
      input_fd = $fopen(input_name, "r");
      if (!input_fd) $fatal(1, "open IQ");
      feed = 1;
      while (feed) @(negedge cpuclk);
      $fclose(input_fd);
      repeat (30) @(negedge lclk);
    end
  endtask
  integer writes = 0;
  reg [767:0] frozen_header;
  reg freeze_window = 0;
  reg [31:0] frozen_ram[0:511];
  integer mi;
  always @(posedge lclk) begin
    if (dut.source_resetn) begin
      check(!dut.phy_frame_pop_src, "retained control never drives legacy pop");
      if (dut.state_src == dut.TRANSPORT_HEADER)
        check(UNBOUND_RX && dut.cmd_command_src == dut.PHY_READ && dut.fast_rx_src,
              "only unbound GFSK POLL writes header RAM");
    end
    if (dut.phy_ram_we_src && dut.source_resetn && !dut.phy_cancel_src &&
            dut.phy_frame_valid_src) begin
      check(!freeze_window, "background queue cannot write frozen CPU RAM");
      check(!dut.window_ready_cpu && !dut.read_pending_cpu && !dut.window_read_cpu,
            "snapshot writer exclusive");
      writes = writes + 1;
    end
    if (dut.source_resetn) begin
      check(dut.i_phy_queue.cancel == (dut.phy_cancel_src || dut.phy_cfg_src),
            "queue shares health/config cancellation");
      check(
          dut.rx_ev_header_ok_src == (dut.phy_live_src ? dut.ev_header_ok_raw : 0) &&
                    dut.rx_ev_body_ok_src == (dut.phy_live_src ? dut.ev_body_ok_raw : 0) &&
                    dut.rx_ev_body_fail_src == (dut.phy_live_src ? dut.ev_body_fail_raw : 0) &&
                    dut.rx_ev_truncated_src == (dut.phy_live_src ? dut.ev_truncated_raw : 0),
          "reply verdict seams unchanged");
    end
  end
  function [7:0] payload(input integer ident, input integer a);
    payload = ((73 * a) ^ (a >> 3) ^ (a >> 8) ^ (ident * 29) ^ 8'h5a) & 255;
  endfunction
  function [31:0] expected_word(input integer ident, input integer a, input integer length);
    integer b;
    begin
      expected_word = 0;
      for (b = 0; b < 4; b = b + 1)
      if (a + b < length) expected_word[b*8+:8] = payload(ident, a + b);
    end
  endfunction
  string  vector_dir;
  integer epoch = 15600;
  task configure_session(input bit conn, input integer rate = 0);
    begin
      if (epoch != 15600) begin
        cmd(2, 0);
        cmd(3, 0);
      end
      epoch = epoch + 1;
      wr('h01c, 1, 0);
      wr('h014, epoch, 0);
      wr('h018, 0, 0);
      cmd(1, 0);
      wr('h07c, (conn ? 32'h0166a275 : 32'h00ffffff) | (rate << 26), 0);
      wr('h080, conn ? 32'ha1551234 : 32'h00555555, 0);
      wr('h078, 77, 0);
      cmd(6, 0);
      repeat (100) @(negedge lclk);
      #1;
      check(dut.owner_epoch_valid_cpu, "configured live owner");
    end
  endtask
  task send_case(input integer ident);
    begin
      $display("SEND_RX_QUEUE_CONTROL id=%0d epoch=%0d cycles=%0d", ident, epoch, cycles);
      $fflush();
      input_name = $sformatf("%s/iq-%0d.txt", vector_dir, ident);
      waveform();
      // Only a bounded test wait. This is not a new production service bound.
      repeat (4300) @(negedge lclk);
      // The feeder changes vi/vq on this edge. Allow the real cadence checker
      // combinational cone to settle before inspecting handshake qualification.
      #1;
      $display("SEALED_RX_QUEUE_CONTROL id=%0d count=%0d cycles=%0d", ident, dut.i_phy_queue.count,
               cycles);
      $fflush();
    end
  endtask
  task save_frozen;
    begin
      frozen_header = dut.phy_snapshot_cpu;
      for (mi = 0; mi < 512; mi = mi + 1) frozen_ram[mi] = dut.phy_payload_ram[mi];
      freeze_window = 1;
    end
  endtask
  task verify_frozen;
    begin
      check(dut.phy_snapshot_cpu === frozen_header, "background copy preserves CPU header");
      for (mi = 0; mi < 512; mi = mi + 1)
      check(dut.phy_payload_ram[mi] === frozen_ram[mi], "background copy preserves ALL CPU RAM");
    end
  endtask
  task reserve(input [1:0] slots);
    begin
      @(negedge lclk);
      while (!reserve_ready) @(negedge lclk);
      reserve_token++;
      reserve_mask = slots;
      // The first real frame is in-window. The second starts beyond it.
      observation_close = dut.rx_now32_src + 4096;
      reserve_request = 1;
      @(negedge lclk);
      reserve_request = 0;
      check(reserve_done && credit_token == reserve_token && credit_mask == slots,
            "reservation granted before IQ");
    end
  endtask
  task retire;
    begin
      @(negedge lclk);
      source_retire = 3;
      @(negedge lclk);
      source_retire = 0;
      check(!observation_valid && !credit_mask && !capacity_drops, "event retired without loss");
    end
  endtask
  task slot_command(input integer op, input bit slot, input integer gen, input integer code);
    integer wait_cycles;
    begin
      @(posedge cpuclk);
      slot_op <= op;
      slot_index <= slot;
      slot_generation <= gen;
      slot_request <= ~slot_request;
      @(negedge cpuclk);
      wait_cycles = 0;
      while (slot_ack != slot_request && wait_cycles < 20000) begin
        @(negedge cpuclk);
        wait_cycles = wait_cycles + 1;
      end
      check(slot_ack == slot_request && slot_code == code, $sformatf(
            "CPU slot response op=%0d index=%0d gen=%0d code=%0d want=%0d",
            op,
            slot,
            gen,
            slot_code,
            code
            ));
    end
  endtask
  reg [767:0] expected_slot_snapshot;
  integer elapsed, copy_bytes, before_writes;
  reg monitor_copy = 0, aborted = 0, prior_ack;
  always @(posedge lclk) begin
    if (dut.slot_header) begin
      check(!monitor_copy && slot_request != slot_ack, "single outstanding COPY");
      monitor_copy = 1;
      aborted = 0;
      elapsed = 0;
      copy_bytes = dut.phy_frame_length_src;
      before_writes = writes;
      prior_ack = dut.ack_toggle_src;
      expected_slot_snapshot = 0;
      expected_slot_snapshot[36+:2] = {dut.phy_frame_connect_src, dut.phy_frame_crc32_src};
      expected_slot_snapshot[192+:32] = dut.phy_frame_sample_src[31:0];
      expected_slot_snapshot[256+:12] = dut.phy_frame_segment_src[11:0];
      expected_slot_snapshot[320+:11] = dut.phy_frame_length_src;
      expected_slot_snapshot[352+:20] = dut.phy_frame_info_src;
    end else if (monitor_copy) begin
      elapsed++;
      check(slot_request != slot_ack && dut.ack_toggle_src == prior_ack,
            "neither clock acknowledges an unfinished COPY");
      check(slot_held[slot_index], "COPY preserves sealed ownership");
      if (elapsed == 1)
        check(dut.state_src == (copy_bytes ? dut.PHY_WAIT : dut.PHY_POP),
              "COPY enters payload or empty completion directly");
      if (dut.copy_active) begin
        check(dut.i_phy_queue.copy_in_progress[slot_index], "frame pinned through last edge");
        if (dut.copy_lost) aborted = 1;
      end
      check(dut.slot_copy_done_src == (dut.state_src == dut.DONE),
            "one completion pulse following final write or abort");
      if (dut.state_src == dut.ACK) begin
        check(!dut.i_phy_queue.copy_in_progress, "reference returned before ACK");
        if (aborted)
          check(dut.result_src == dut.SOURCE_FAULT && dut.phy_snapshot_src == 0,
                "abort clears unpublished identity");
        else begin
          check(elapsed == (copy_bytes ? 2 * copy_bytes + 4 : 3), "exact COPY to ACK latency");
          check(writes - before_writes == (copy_bytes + 3) / 4, "exact snapshot write count");
          $display("COPY_ACK length=%0d clocks=%0d", copy_bytes, elapsed);
        end
        monitor_copy = 0;
        #1;
        check(dut.ack_toggle_src != prior_ack, "source ACK toggles on ACK edge");
      end
    end
  end
  task abort_copy;
    begin
      fork
        slot_command(0, 0, 1, 2);
        begin
          // Inject loss of the granted bank after at least one payload write.
          wait (dut.state_src == dut.PHY_WAIT && dut.phy_copy_addr_src == 8);
          @(negedge lclk);
          force dut.phy_frame_valid_src = 0;
          @(negedge lclk);
          release dut.phy_frame_valid_src;
        end
      join
      check(aborted && !monitor_copy && slot_snapshot === 0 && slot_held == 1 && generation0 == 1,
            "abort faults without pop or partial header");
    end
  endtask
  task slot_copy(input integer ident, input integer length, input bit slot, input integer gen);
    integer a;
    begin
      slot_command(0, slot, gen, 0);
      check(slot_snapshot[320+:32] == length, "indexed snapshot length");
      check(slot_snapshot === expected_slot_snapshot, "compact header matches sealed frame");
      for (a = 0; a < (length + 3) / 4; a = a + 1) begin
        @(posedge cpuclk);
        slot_read <= 1;
        slot_addr <= a;
        @(posedge cpuclk);
        #1;
        check(slot_data === expected_word(ident, 4 * a, length), $sformatf(
              "indexed payload id=%0d word=%0d", ident, a));
      end
      @(posedge cpuclk);
      slot_read <= 0;
      @(negedge cpuclk);
      check(slot_held[slot], "snapshot copy never pops");
      $display("CASE_RX_RETAIN_CONTROL id=%0d length=%0d slot=%0d gen=%0d", ident, length, slot,
               gen);
    end
  endtask
  task check_transport_mmio;
    begin
      for (integer address = 'h100; address < 'hc00; address += 4) begin
        rd(address, value, 2);
        check(value === 0, "disabled legacy window");
      end
      for (integer opcode = 7; opcode <= 11; opcode++) wr('h010, ((seq + 1) << 8) | opcode, 2);
      cmd(5, 0);
      for (integer address = 'h030; address < 'h050; address += 4) begin
        rd(address, value);
        check(value === 0, "omitted record snapshot counters");
      end
      check(
          {dut.rx_now32_src, dut.rx_abs_now32_src, dut.rx_base32_src} ===
            {dut.rx_now_src[31:0], dut.rx_absolute_now_src[31:0], dut.rx_source_base_src[31:0]},
          "source clock modular time exports");
    end
  endtask
  task unbound_cases;
    for (integer rate = 1; rate <= 2; rate++) begin
      configure_session(1, rate);
      check(dut.rx_fast_exclusive_cpu && !dut.rx_link_rate_cpu, "unbound GFSK owns parser");
      cmd(7, 0);
      rd('h104, value);
      check(value == 0, "empty POLL");
      send_case(4 + rate);
      cmd(7, 0);
      for (integer word_index = 0; word_index < 24; word_index++) begin
        rd('h100 + word_index * 4, value);
        check(value == dut.phy_snapshot_src[word_index*32+:32], "all passive header words held");
      end
      rd('h104, value);
      check(value == 'h27, "POLL flags");
      rd('h128, value);
      check(value == 19, "POLL length");
      rd('h134, value);
      check(value == seq, "POLL sequence");
      for (integer offset = 0; offset < 20; offset += 4) begin
        rd('h160 + offset, value);
        check(value == expected_word(4 + rate, offset, 19), "unbound GFSK payload and tail mask");
      end
      cmd(5, 0);
      rd('h128, value);
      check(value == 19, "observation status leaves passive header intact");
      cmd(7, 0);
      rd('h104, value);
      check(value == 0 && !slot_held, "POLL consumes only the parser bank");
    end
    $display("PASS_GFSK_POLL checks=%0d cycles=%0d", checks, cycles);
    $finish;
  endtask
  task retained_control_cases;
    begin
      reserve(3);
      send_case(1);
      send_case(2);
      check(slot_held == 3 && slot_oldest == 0, "two retained real decoder frames");
      slot_copy(2, 2047, 1, 0);
      slot_copy(2, 2047, 1, 0);
      slot_copy(1, 256, 0, 0);
      check_transport_mmio();
      save_frozen();
      // Destructive legacy READ is rejected before entering the source mailbox.
      wr('h010, ((seq + 1) << 8) | 7, 2);
      verify_frozen();
      freeze_window = 0;
      configure_session(1);
      check(slot_held == 3 && generation0 == 0 && generation1 == 0,
            "STOP FLUSH INIT PHY_ENABLE preserve retained identities");
      slot_copy(2, 2047, 1, 0);
      // ACK-first and RELEASE-first each leave one half of ownership held.
      slot_command(1, 0, 0, 0);
      slot_command(2, 1, 0, 0);
      slot_command(3, 0, 0, 0);
      slot_command(3, 1, 0, 0);
      check(slot_held == 3, "independent ACK RELEASE facts cross mailbox");
      slot_command(0, 1, 0, 2);
      slot_command(2, 0, 0, 0);
      slot_command(1, 1, 0, 0);
      check(slot_held == 0 && generation0 == 1 && generation1 == 1,
            "both orderings reclaimed exactly once");
      retire();
      reserve(1);
      send_case(3);
      save_frozen();
      slot_command(0, 0, 0, 1);
      slot_command(4, 0, 0, 1);
      check(slot_held == 1 && generation0 == 1, "stale CDC copy and reclaim rejected");
      verify_frozen();
      freeze_window = 0;
      abort_copy();
      slot_copy(3, 256, 0, 1);
      slot_command(1, 0, 1, 0);
      slot_command(2, 0, 1, 0);
      slot_command(4, 0, 1, 2);
      check(slot_held == 1, "producer drain required");
      slot_command(3, 0, 1, 0);
      retire();
      configure_session(0);
      reserve(1);
      send_case(4);
      slot_copy(4, 0, 0, 2);
      $display("PASS_RX_RETAIN_CONTROL checks=%0d cycles=%0d", checks, cycles);
      $finish;
    end
  endtask
  initial begin
    if (!$value$plusargs("DIR=%s", vector_dir)) $fatal(1, "vector directory");
    repeat (8) @(negedge lclk);
    psresetn = 1;
    repeat (8) @(negedge lclk);
    rd(4, value);
    check(value == 'h1000c, "control version");
    rd(8, value);
    check(value == 32'h1007e, "connected rates and permission without passive factory bits");
    wr('h07c, 32'h11000000, 2);
    wr('h07c, 32'h1d000000, 2);
    if (UNBOUND_RX) unbound_cases();
    wr('h07c, 32'h05a27500, 2);
    wr('h07c, 32'h09a27500, 2);
    wr('h07c, 32'h25a27500, 0);
    wr('h07c, 32'h29a27500, 0);
    configure_session(1);
    retained_control_cases();
  end
endmodule
