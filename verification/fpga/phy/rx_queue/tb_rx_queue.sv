// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_rx_queue #(
    parameter SERVICE_TEST = 0,
    parameter LMAC_TEST = 0
);
  reg clk = 0;
  always #5 clk = ~clk;
  reg rst = 1, cancel = 0, s_valid = 0, ready = 0;
  reg conn = 0, wide = 0;
  reg [10:0] len = 0, addr = 0;
  reg [19:0] info = 0;
  reg [63:0] sample = 0, segment = 0;
  reg [1:0] phase = 0;
  wire consume, valid;
  wire [10:0] src_addr, length;
  reg  [7:0] src_data;
  wire [7:0] data;
  wire out_conn, out_wide;
  wire [19:0] out_info;
  wire [63:0] out_sample, out_segment;
  wire [1:0] out_phase;
  integer id = 0, checks = 0, cycles = 0, consumed = 0, written = 0, last_write = -1;
  function [7:0] payload(input integer ident, input integer a);
    payload = ((73 * a) ^ (a >> 3) ^ (a >> 8) ^ (ident * 29) ^ 8'h5a) & 255;
  endfunction
  // Deliberately registered source data: a combinational mock would hide a
  // one-byte shift in the queue's WAIT/COPY protocol.
  always @(posedge clk) if (s_valid) src_data <= payload(id, src_addr);
  reg slot_request = 0, slot_index = 0, copy_done = 0;
  reg [ 2:0] slot_op = 0;
  reg [31:0] slot_generation = 0;
  wire slot_ready, slot_done, published, published_slot, oldest_slot;
  wire [1:0] slot_code, held, released, acked, copying, drained;
  wire [31:0] generation0, generation1;
  reg reserve_request = 0, expect_drop = 0;
  wire observation_self;
  reg [31:0] observation_window_open = 0, observation_window_close = 32'h7fffffff;
  reg [3:0] reserve_token = 4'd1, observation_token = 0;
  reg [1:0] reserve_mask = 0, observation_retire = 0;
  wire reserve_ready, reserve_done;
  wire [3:0] credit_token;
  wire [1:0] reservation_ok;
  wire [1:0] credit_mask, observation_valid;
  wire [15:0] capacity_drops;
  wire [127:0] observation0, observation1;
  reg failure_valid = 0, failure_crc = 0;
  reg freeze = 0, freeze_keep = 0;
  reg lmac_reset = 1, lmac_install = 0, lmac_allow = 1;
  reg lmac_initial_sn = 0, lmac_initial_nesn = 0;
  reg [63:0] lmac_connection = 9;
  wire lmac_ready, lmac_quiet;
  wire [175:0] lmac_state;
  reg cpu_clk = 0, context_valid_cpu = 0, clear_cpu = 0;
  always #7 cpu_clk = ~cpu_clk;
  wire binding_hold, binding_ready;
  wire enable_src, reset_src, install_src, initial_sn_src, initial_nesn_src;
  wire [63:0] connection_src;
  generate
    if (LMAC_TEST == 2) begin : binding
      sle_io_rx_owner dut (
          .cpu_clk(cpu_clk),
          .cpu_resetn(!rst),
          .context_valid_cpu(context_valid_cpu),
          .clear_cpu(clear_cpu),
          .connection_cpu(lmac_connection),
          .epoch_cpu(64'd1),
          .initial_sn_cpu(lmac_initial_sn),
          .initial_nesn_cpu(lmac_initial_nesn),
          .plain_seed_cpu(78'd0),
          .security_cpu(721'd0),
          .hold_cpu(binding_hold),
          .ready_cpu(binding_ready),
          .source_clk(clk),
          .source_resetn(!rst),
          .source_quiet(lmac_quiet),
          .source_closed(1'b1),
          .source_ready(lmac_ready),
          .source_frozen(freeze),
          .enable_src(enable_src),
          .reset_src(reset_src),
          .install_src(install_src),
          .connection_src(connection_src),
          .initial_sn_src(initial_sn_src),
          .initial_nesn_src(initial_nesn_src)
      );
    end else begin : direct_binding
      assign enable_src = LMAC_TEST != 0;
      assign reset_src = lmac_reset;
      assign install_src = lmac_install;
      assign connection_src = lmac_connection;
      assign initial_sn_src = lmac_initial_sn;
      assign initial_nesn_src = lmac_initial_nesn;
      assign binding_hold = 0;
      assign binding_ready = lmac_ready;
    end
  endgenerate
  sle_phy_rx_frame_queue #(
      .RETAIN_SLOTS(1),
      .RX_RESERVATIONS(1),
      .RX_LMAC(1)
  ) dut (
      .clk(clk),
      .rst(rst),
      .cancel(cancel),
      .s_valid(s_valid),
      .s_consume(consume),
      .s_connect(conn),
      .s_crc32(wide),
      .s_length(len),
      .s_info(info),
      .s_sample(sample),
      .s_segment(segment),
      .s_phase(phase),
      .s_rd_addr(src_addr),
      .s_rd_data(src_data),
      .frame_valid(valid),
      .frame_ready(ready),
      .frame_connect(out_conn),
      .frame_crc32(out_wide),
      .frame_length(length),
      .frame_info(out_info),
      .frame_sample(out_sample),
      .frame_segment(out_segment),
      .frame_phase(out_phase),
      .rd_addr(addr),
      .rd_data(data),
      .slot_request(slot_request),
      .slot_op(slot_op),
      .slot_index(slot_index),
      .slot_generation(slot_generation),
      .slot_ready(slot_ready),
      .slot_done(slot_done),
      .slot_code(slot_code),
      .copy_done(copy_done),
      .held(held),
      .release_requested(released),
      .all_results_acked(acked),
      .copy_in_progress(copying),
      .producer_drained(drained),
      .generation0(generation0),
      .generation1(generation1),
      .published(published),
      .published_slot(published_slot),
      .oldest_slot(oldest_slot),
      .reserve_request(reserve_request),
      .reserve_token(reserve_token),
      .reserve_mask(reserve_mask),
      .reserve_ready(reserve_ready),
      .reserve_done(reserve_done),
      .credit_token(credit_token),
      .credit_mask(credit_mask),
      .reservation_ok(reservation_ok),
      .observation_retire(observation_retire),
      .observation_token(observation_token),
      .observation_window_open(observation_window_open),
      .observation_window_close(observation_window_close),
      .observation_self(observation_self),
      .s_last_low(sample[23:0] + 24'd999),
      .failure_valid(failure_valid),
      .failure_crc(failure_crc),
      .failure_anchor(64'd80),
      .failure_terminal_low(24'd900),
      .failure_info(20'h818),
      .capacity_drops(capacity_drops),
      .observation_valid(observation_valid),
      .observation0(observation0),
      .observation1(observation1),
      .freeze(freeze),
      .freeze_keep_window(freeze_keep),
      .lmac_enable(enable_src),
      .lmac_reset(reset_src),
      .lmac_install(install_src),
      .lmac_initial_sn(initial_sn_src),
      .lmac_initial_nesn(initial_nesn_src),
      .lmac_connection(connection_src),
      .lmac_allow(lmac_allow),
      .lmac_ready(lmac_ready),
      .lmac_quiet(lmac_quiet),
      .lmac_state(lmac_state)
  );
  task check(input bit okay, input string why);
    begin
      checks = checks + 1;
      if (okay !== 1'b1) $fatal(1, "%s cycle=%0d", why, cycles);
    end
  endtask
  always @(posedge clk) begin
    cycles = cycles + 1;
    if (cycles > 80000) $fatal(1, "bounded timeout");
    if (!rst && !cancel) begin
      check(dut.count <= 2, "bounded occupancy");
      if (dut.copy_write) begin
        check(src_addr == written, "ordered source reads");
        written = written + 1;
        last_write = cycles;
        check(dut.count == 0 || dut.tail != dut.head, "writer cannot overwrite sealed head");
      end
      if (consume) begin
        if (expect_drop) check(written == 0, "discard writes no bytes");
        else begin
          check(written == len, "consume after all bytes");
          if (len != 0) check(last_write < cycles, "last byte landed BEFORE consume");
        end
        consumed = consumed + 1;
      end
      if (dut.pop)
        check(
            released[dut.reclaim_slot] && acked[dut.reclaim_slot] &&
              drained[dut.reclaim_slot] && !copying[dut.reclaim_slot],
            "reclaim requires all ownership facts");
    end
  end
  task offer(input integer ident, input integer length_arg);
    begin
      @(negedge clk);
      id = ident;
      len = length_arg;
      info = ident + 20'h12340;
      sample = ident * 1000;
      segment = ident + 7;
      phase = ident % 4;
      conn = (length_arg != 0);
      wide = ident % 2;
      written = 0;
      s_valid = 1;
    end
  endtask
  task seal;
    begin
      while (!consume) @(negedge clk);
      @(posedge clk);
      @(negedge clk);
      s_valid = 0;
    end
  endtask
  task verify(input integer ident, input integer length_arg);
    integer j;
    begin
      check(
          valid && length == length_arg && out_info == ident + 20'h12340 && out_sample ==
                    ident * 1000 && out_segment == ident + 7 && out_phase == ident % 4 &&
                    out_conn == (length_arg != 0) && out_wide == ident % 2,
          "held metadata identity");
      for (j = 0; j < length_arg; j = j + 1) begin
        @(negedge clk);
        addr = j;
        @(posedge clk);
        #1;
        check(data === payload(ident, j), "synchronous complete payload");
      end
    end
  endtask
  task command(input integer op, input bit slot, input integer gen, input integer code);
    begin
      @(negedge clk);
      while (!slot_ready) @(negedge clk);
      slot_op = op;
      slot_index = slot;
      slot_generation = gen;
      slot_request = 1;
      @(negedge clk);
      slot_request = 0;
      while (!slot_done) @(negedge clk);
      check(slot_code == code, $sformatf(
            "slot op=%0d index=%0d gen=%0d code=%0d expected=%0d", op, slot, gen, slot_code, code));
    end
  endtask
  task finish_copy;
    begin
      @(negedge clk);
      copy_done = 1;
      @(negedge clk);
      copy_done = 0;
    end
  endtask
  task retained_copy(input integer ident, input integer size, input bit slot, input integer gen);
    begin
      command(0, slot, gen, 0);
      check(copying[slot], "accepted copy pins indexed bank");
      verify(ident, size);
      finish_copy();
      check(held[slot] && !copying[slot], "copy completion preserves ownership");
    end
  endtask
  task dispose(input bit slot, input integer gen);
    begin
      command(1, slot, gen, 0);
      command(2, slot, gen, 0);
      command(3, slot, gen, 0);
      repeat (8) @(negedge clk);
      check(!held[slot], "all four facts reclaim bank");
    end
  endtask
  task set_context(input bit self_kind, input [3:0] token);
    begin
      @(negedge clk);
      // All offer() tags fit below 0x7fffffff. Move the window, never
      // drive the class bit. Directed boundary cases below keep it fixed.
      observation_window_open = self_kind ? 32'h70000000 : 0;
      observation_window_close = self_kind ? 32'h70010000 : 32'h7fffffff;
      observation_token = token;
      repeat (4) @(negedge clk);
    end
  endtask
  task reserve(input [1:0] mask);
    begin
      // Binding ACK is observed on cpu_clk; launch the source request
      // on its own falling edge so every pulse spans a sampling edge.
      @(negedge clk);
      while (!reserve_ready) @(negedge clk);
      reserve_mask = mask;
      reserve_request = 1;
      @(negedge clk);
      reserve_request = 0;
      check(reserve_done && credit_mask == mask && credit_token == reserve_token,
            "source registered token grant");
      repeat (4) @(negedge clk);
    end
  endtask
  task retire_all;
    begin
      @(negedge clk);
      observation_retire = 3;
      @(negedge clk);
      observation_retire = 0;
      repeat (4) @(negedge clk);
      reserve_token = reserve_token + 1;
    end
  endtask
  task drop_frame(input integer ident, input integer size);
    reg [15:0] before_drops;
    begin
      before_drops = capacity_drops;
      expect_drop  = 1;
      offer(ident, size);
      seal();
      repeat (6) @(negedge clk);
      check(capacity_drops == before_drops + 1 && written == 0,
            "one discard per consumed candidate group, no payload write");
      expect_drop = 0;
    end
  endtask
  task reservation_cases;
    integer cls, n;
    reg [ 3:0] first_token;
    reg [15:0] before_drops;
    begin
      for (cls = 0; cls < 2; cls = cls + 1) begin
        reserve(1 << cls);
        set_context(!cls, reserve_token);
        drop_frame(3, 19);
        check(credit_mask == (1 << cls), "opposite class cannot steal credit");
        set_context(cls, reserve_token - 1);
        drop_frame(4, 19);
        check(credit_mask == (1 << cls), "stale event cannot steal credit");
        set_context(cls, reserve_token);
        offer(cls + 1, 19);
        seal();
        check(held == (1 << cls) && observation_valid == (1 << cls),
              "only matching class publishes");
        retained_copy(cls + 1, 19, cls, 0);
        dispose(cls, 0);
        retire_all();
      end
      reserve(3);
      set_context(0, reserve_token);
      offer(5, 2047);
      seal();
      set_context(1, reserve_token);
      offer(6, 256);
      seal();
      check(held == 3 && credit_mask == 0 && observation_valid == 3,
            "both physical banks occupied, no reply credit");
      drop_frame(7, 12);
      retained_copy(5, 2047, 0, 1);
      retained_copy(6, 256, 1, 1);
      check(
          observation0[127:108] == {1'b1,3'd0,8'd0,8'h22} &&
                  observation0[87:64] == 5999 && observation0[63:0] == 5000,
          "successful facts retain exact source tags and header");
      ready = 1;
      repeat (4) @(negedge clk);
      ready = 0;
      check(held == 3 && !dut.pop, "legacy ready cannot release retained slot");
      command(1, 0, 1, 0);
      command(3, 0, 1, 0);
      command(4, 0, 1, 2);
      check(held[0] && acked[0] && drained[0] && !released[0], "blocked by RELEASE");
      command(2, 1, 1, 0);
      command(3, 1, 1, 0);
      command(4, 1, 1, 2);
      check(held[1] && released[1] && drained[1] && !acked[1], "blocked by ACK_ALL");
      command(0, 1, 1, 2);
      command(0, 0, 1, 0);
      command(2, 0, 1, 0);
      command(4, 0, 1, 2);
      check(held[0] && copying[0], "blocked by copy reference");
      verify(5, 2047);
      finish_copy();
      // A stale request on the actual reclaim edge must see the new generation.
      while (!(dut.reclaim && slot_ready)) @(negedge clk);
      slot_request = 1;
      slot_op = 0;
      slot_index = 0;
      slot_generation = 1;
      @(negedge clk);
      slot_request = 0;
      while (!slot_done) @(negedge clk);
      check(slot_code == 1 && generation0 == 2 && !copying[0],
            "same-edge reclaim wins and stale copy is rejected");
      check(held == 2 && oldest_slot == 1, "oldest advances after older reclaim");
      command(1, 1, 1, 0);
      repeat (8) @(negedge clk);
      check(!held && generation1 == 2, "RELEASE-first reclaims");
      retire_all();
      reserve(1);
      set_context(0, reserve_token);
      failure_crc   = 1;
      failure_valid = 1;
      @(negedge clk);
      failure_valid = 0;
      check(
          observation_valid == 1 && held == 0 && credit_mask == 0 &&
                  observation0 == {1'b0,3'd5,8'd11,8'h32,20'h818,24'd900,64'd80},
          "header-associated CRC failure fact without FRAME");
      repeat (5) @(negedge clk);
      check(observation_valid == 1, "failure held until explicit retirement");
      // Two independent rejected groups on one edge count twice.
      before_drops = capacity_drops;
      expect_drop  = 1;
      offer(8, 1);
      repeat (2) @(negedge clk);  // registered per-group class is now ready
      failure_valid = 1;
      @(negedge clk);
      failure_valid = 0;
      check(capacity_drops == before_drops + 2, "simultaneous drops count independently");
      seal();
      repeat (4) @(negedge clk);
      check(capacity_drops == before_drops + 2, "simultaneous group drops counted once");
      expect_drop = 0;
      retire_all();
      // Reuse the 4-bit value only after 16 empty, explicitly drained
      // reservations. No old credit or observation survives the boundary.
      first_token = reserve_token;
      for (n = 0; n < 16; n = n + 1) begin
        reserve(1);
        set_context(0, reserve_token);
        check(reservation_ok == 1, "current token grants exactly one class");
        retire_all();
        check(reservation_ok == 0 && observation_valid == 0 && held == 0,
              "retirement drains token before reuse");
      end
      check(reserve_token == first_token, "token repeats after sixteen reservations");
      set_context(0, reserve_token);
      check(reservation_ok == 0, "repeated token alone cannot resurrect retired credit");
      reserve(1);
      offer(9, 0);
      sample = 64'h123456fffff0;
      seal();
      check(
          observation_valid == 1 && observation0[63:0] == 64'h123456fffff0 &&
                  observation0[87:64] == 24'd983 && observation0[115:108] == 8'h02,
          "repeated token admits new empty frame and retains terminal across low24 wrap");
      command(0, 0, 2, 0);
      check(copying[0] && out_sample == 64'h123456fffff0 && length == 0,
            "wrapped empty frame keeps indexed metadata");
      finish_copy();
      dispose(0, 2);
      retire_all();
      reserve(1);
      set_context(0, reserve_token);
      failure_crc   = 0;
      failure_valid = 1;
      @(negedge clk);
      failure_valid = 0;
      check(
          observation0 == {1'b0,3'd5,8'd12,8'h42,20'h818,24'd900,64'd80} &&
                  dut.observation.length_mem[0] == 0,
          "disqualified fact uses shared metadata and zero length");
      retire_all();
      freeze_cases();
      window_cases();
      // Saturation injection tests arithmetic only, no fabricated packet result.
      @(negedge clk);
      dut.observation.capacity_drops = 16'hffff;
      expect_drop = 1;
      offer(8, 1);
      seal();
      check(capacity_drops == 16'hffff, "capacity drops saturate");
      // Both rejected groups at the saturation boundary still count
      // on the same edge, with no wrap and no deferred increment.
      @(negedge clk);
      dut.observation.capacity_drops = 16'hfffe;
      offer(8, 1);
      repeat (2) @(negedge clk);
      failure_valid = 1;
      @(negedge clk);
      failure_valid = 0;
      check(capacity_drops == 16'hffff, "two simultaneous drops saturate without wrap");
      seal();
      repeat (4) @(negedge clk);
      check(capacity_drops == 16'hffff, "saturated simultaneous drops settle once");
      expect_drop = 0;
      $display("PASS_RX_RESERVATIONS checks=%0d cycles=%0d", checks, cycles);
    end
  endtask
  // Phase 6 FREEZE cut: the queue's IDLE admission edge is the arbitration
  // point (freeze is a registered level here as in the coordinator).
  localparam [19:0] STOPPED_FACT = {1'b0, 3'd5, 8'd21, 8'h42};
  task freeze_cases;
    reg [15:0] before_drops;
    integer late;
    begin
      for (late = 0; late < 2; late = late + 1) begin
        reserve(1);
        set_context(0, reserve_token);
        before_drops = capacity_drops;
        expect_drop  = !late;
        offer(10 + late, 40);
        @(negedge clk);
        @(negedge clk);
        if (late) @(negedge clk);
        freeze = 1;  // late=0: on the admission edge; late=1: one edge after
        seal();
        repeat (4) @(negedge clk);
        if (!late) begin
          check(
              observation_valid == 1 && held == 0 && credit_mask == 0 &&
                          written == 0 && observation0[127:108] == STOPPED_FACT &&
                          dut.observation.length_mem[0] == 0 && capacity_drops == before_drops,
              "FREEZE wins on the admission edge: reservation FAILED/STOPPED, no bytes");
          check(dut.groups_drained, "cut candidate drains");
        end else begin
          check(held == 1 && observation0[127:108] == {1'b1, 3'd0, 8'd0, 8'h22},
                "frame admitted before FREEZE finishes copy and publication");
          // Published frame retained; drain does not require empty banks.
          check(dut.groups_drained && held == 1, "drain with retained frame");
          retained_copy(11, 40, 0, 3);
          dispose(0, 3);
        end
        expect_drop = 0;
        retire_all();
        freeze = 0;
      end
      // After FREEZE: unreserved groups are consumed and counted only.
      freeze = 1;
      drop_frame(12, 9);
      check(observation_valid == 0 && held == 0, "post-FREEZE group gets no ownership");
      // Failure verdict reaching the queue after FREEZE also loses.
      reserve(1);
      set_context(0, reserve_token);
      failure_crc   = 1;
      failure_valid = 1;
      @(negedge clk);
      failure_valid = 0;
      check(observation0 == {STOPPED_FACT, 20'h818, 24'd900, 64'd80},
            "post-FREEZE failure settles FAILED/STOPPED");
      retire_all();
      // A reply EVENT keeps its window bank; the other bank is still cut.
      freeze_keep = 1;
      reserve(3);
      set_context(0, reserve_token);
      offer(13, 5);
      seal();
      check(held == 1 && observation0[127:108] == {1'b1, 3'd0, 8'd0, 8'h22},
            "kept window bank publishes its decided frame");
      set_context(1, reserve_token);
      expect_drop = 1;
      offer(14, 5);
      seal();
      expect_drop = 0;
      repeat (4) @(negedge clk);
      check(held == 1 && observation_valid == 3 && observation1[127:108] == STOPPED_FACT,
            "other bank still FAILED/STOPPED under kept window");
      dispose(0, 4);
      retire_all();
      freeze = 0;
      freeze_keep = 0;
    end
  endtask
  task window_cases;
    integer order, at, bank;
    reg [63:0] stamp;
    reg [15:0] before_drops;
    begin
      // An other group both before and after the in-window group. The
      // third group always drops on full bank 1, without stealing bank 0.
      for (order = 0; order < 2; order = order + 1) begin
        reserve(3);
        set_context(0, reserve_token);
        observation_window_open  = 2000;
        observation_window_close = 3000;
        offer(order ? 4 : 1, 19);
        seal();
        offer(2, 19);
        seal();
        check(
            held == 3 && observation0[63:0] == 2000 && observation1[63:0] == (order ? 4000 : 1000),
            "fixed window: open included, other before/after retained independently");
        drop_frame(order ? 1 : 4, 19);
        check(credit_mask == 0 && observation_valid == 3, "third group drops with other bank full");
        retained_copy(2, 19, 0, generation0);
        retained_copy(order ? 4 : 1, 19, 1, generation1);
        dispose(0, generation0);
        dispose(1, generation1);
        retire_all();
      end
      // Both edges, also across a low-32 wrap. Samples immediately
      // before open and exactly at close are other, not window.
      for (order = 0; order < 2; order = order + 1) begin
        for (at = 0; at < 4; at = at + 1) begin
          reserve(3);
          set_context(0, reserve_token);
          observation_window_open  = order ? 32'hfffffff0 : 2000;
          observation_window_close = order ? 32'h00000010 : 3000;
          case (at)
            0: stamp = order ? 64'h12ffffffef : 1999;
            1: stamp = order ? 64'h12fffffff0 : 2000;
            2: stamp = order ? 64'h130000000f : 2999;
            3: stamp = order ? 64'h1300000010 : 3000;
          endcase
          bank = at == 0 || at == 3;
          offer(10, 0);
          sample = stamp;
          seal();
          check(held == (1 << bank) && observation_valid == (1 << bank),
                "half-open per-group class, including low32 wrap");
          check((bank ? observation1[63:0] : observation0[63:0]) == stamp,
                "class compare preserves full sync tag");
          dispose(bank, bank ? generation1 : generation0);
          retire_all();
        end
      end
      // A reply failure concurrent with an other group still consumes
      // window credit. Single metadata port drops the independent group.
      reserve(3);
      set_context(1, reserve_token);
      before_drops = capacity_drops;
      expect_drop  = 1;
      offer(11, 19);
      repeat (2) @(negedge clk);
      check(observation_self, "source group is classified other before failure");
      failure_crc   = 1;
      failure_valid = 1;
      @(negedge clk);
      failure_valid = 0;
      seal();
      check(
          observation_valid == 1 && held == 0 && credit_mask == 2 &&
                  observation0 == {1'b0,3'd5,8'd11,8'h32,20'h818,24'd900,64'd80} &&
                  capacity_drops == before_drops + 1,
          "reply failure always window; coincident other group counted once");
      expect_drop = 0;
      retire_all();
      $display("PASS_RX_WINDOW_CLASS cases=11");
    end
  endtask
  task service_cases;
    integer k, size, offered_cycle;
    begin
      for (k = 0; k < 5; k = k + 1) begin
        case (k)
          0: size = 0;
          1: size = 1;
          2: size = 251;
          3: size = 255;
          4: size = 2047;
        endcase
        reserve(1);
        set_context(0, reserve_token);
        offer(k + 1, size);
        offered_cycle = cycles;
        seal();
        $display("QUEUE_SERVICE length=%0d offer_to_consume=%0d", size, cycles - offered_cycle);
        retained_copy(k + 1, size, 0, k);
        dispose(0, k);
        retire_all();
      end
      $display("PASS_RX_QUEUE_SERVICE checks=%0d cycles=%0d", checks, cycles);
    end
  endtask
  task lmac_bind;
    if (LMAC_TEST == 2) begin
      if (context_valid_cpu) begin
        @(negedge cpu_clk);
        clear_cpu = 1;
        @(negedge cpu_clk);
        clear_cpu = 0;
        while (binding_hold) @(negedge cpu_clk);
        context_valid_cpu = 0;
        repeat (3) @(negedge cpu_clk);
        check(!lmac_ready && reset_src, "CLEAR acknowledged only after source reset");
      end
      context_valid_cpu = 1;
      #1;
      check(binding_hold, "CONTEXT pinned before source installation ACK");
      while (!binding_ready) @(negedge cpu_clk);
      check(
          connection_src == lmac_connection && initial_sn_src == lmac_initial_sn &&
                  initial_nesn_src == lmac_initial_nesn,
          "held CDC installation bundle matches");
    end else begin
      @(negedge clk);
      lmac_reset = 1;
      repeat (2) @(negedge clk);
      lmac_reset   = 0;
      lmac_install = 1;
      @(negedge clk);
      lmac_install = 0;
      repeat (3) @(negedge clk);
    end
    check(lmac_ready, "new connection owner installed");
  endtask
  task lmac_offer(input integer ident, input bit sn);
    reserve(1);
    set_context(0, reserve_token);
    offer(ident, 12);
    info = (12 << 9) | (sn << 3);
    wide = 0;
  endtask
  task lmac_payload(input integer ident);
    command(0, 0, generation0, 0);
    for (integer b = 0; b < 12; b++) begin
      @(negedge clk);
      addr = b;
      @(posedge clk);
      #1;
      check(data == payload(ident, b), "committed private bytes reach indexed IO");
    end
    finish_copy;
    dispose(0, generation0);
    retire_all;
  endtask
  task lmac_cases;
    lmac_bind;
    lmac_offer(1, 0);
    seal;
    check(held == 1 && observation_valid == 1 && lmac_state == {64'd1, 32'h106},
          "new RX publishes together with owner NESN and sequence");
    lmac_payload(1);
    check(lmac_state == 0 && lmac_quiet, "result retirement hides old link facts");
    lmac_offer(1, 0);
    seal;
    check(
        held == 0 && observation_valid == 1 && lmac_state == {64'd2, 32'h10a} &&
              observation0[127:108] == {1'b0, 3'd0, 8'd14, 8'h22},
        "exact duplicate retains success RESULT without another FRAME");
    retire_all;
    lmac_offer(2, 0);
    seal;
    check(held == 0 && lmac_state == 0 && observation0[127:108] == {1'b0, 3'd5, 8'd14, 8'h22},
          "same SN with changed bytes cannot publish or advance link state");
    retire_all;
    lmac_offer(2, 1);
    seal;
    check(held == 1 && lmac_state == {64'd3, 32'h104}, "next SN recovers after rejected duplicate");
    lmac_payload(2);
    reserve(1);
    set_context(0, reserve_token);
    failure_valid = 1;
    failure_crc   = 1;
    @(negedge clk);
    failure_valid = 0;
    repeat (3) @(negedge clk);
    check(held == 0 && observation_valid == 1 && lmac_state == 0 && observation0[115:108] == 8'h32,
          "bad CRC observation has no stale owner snapshot");
    retire_all;
    lmac_offer(3, 0);
    seal;
    check(held == 1 && lmac_state == {64'd4, 32'h106},
          "CRC failure did not advance SN or sequence");
    lmac_payload(3);
    lmac_offer(4, 1);
    while (dut.state != 3) @(negedge clk);
    freeze = 1;
    seal;
    check(held == 0 && lmac_state == 0 && !lmac_ready && observation0[123:116] == 21,
          "FREEZE cancels unpublished RX and isolates owner");
    retire_all;
    check(lmac_quiet, "owner clear waits for retained results and frames");
    freeze = 0;
    lmac_connection = 10;
    lmac_initial_sn = 1;
    lmac_initial_nesn = 1;
    lmac_bind;
    lmac_offer(1, 1);
    seal;
    check(held == 1 && lmac_state == {64'd1, 32'h105},
          "reconciled new connection installs both initial bits");
    if (LMAC_TEST == 2) begin
      @(negedge cpu_clk);
      clear_cpu = 1;
      @(negedge cpu_clk);
      clear_cpu = 0;
      repeat (20) @(negedge clk);
      check(binding_hold && lmac_ready && held == 1,
            "CLEAR cannot reset owner or release CONTEXT while FRAME/RESULT retained");
    end
    lmac_payload(1);
    if (LMAC_TEST == 2) begin
      while (binding_hold) @(negedge cpu_clk);
      check(!lmac_ready && reset_src, "last disposition completes source CLEAR ACK");
    end
    $display("PASS_RX_LMAC checks=%0d cycles=%0d", checks, cycles);
  endtask
  initial begin
    repeat (3) @(negedge clk);
    rst = 0;
    if (LMAC_TEST) begin
      lmac_cases;
      $finish;
    end
    if (SERVICE_TEST) begin
      service_cases();
      $finish;
    end
    reservation_cases();
    $finish;
  end
endmodule
