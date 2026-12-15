// SPDX-License-Identifier: AGPL-3.0-only
module tb_dac_stream;
  timeunit 1ns; timeprecision 1ps;
  reg s_clk = 0, dac_clk = 0, clock_run = 1, resetn = 0;
  always #5 s_clk = ~s_clk;
  always #17 if (clock_run) dac_clk = ~dac_clk;
  reg tick_phase = 0, tick_enable = 1;
  wire dac_tick = tick_phase && tick_enable;
  reg [31:0] now = 0;
  always @(posedge dac_clk) begin
    tick_phase <= ~tick_phase;
    if (dac_tick) now <= now + 1'b1;
  end

  reg job_begin = 0, job_gate = 0, cancel = 0, s_valid = 0;
  reg [31:0] job_gate_time = 0;
  reg [15:0] job_id = 16'h9180;
  wire [15:0] job_epoch = 16'hdeed, job_frame_id = job_id ^ 16'hacbd;
  wire [16:0] job_samples = 35;
  wire source_profile_ok = 1, now_valid = 1;
  wire dac_profile_ok, dac_expect_sample, underflow;
  wire job_ready, producer_cancel, job_reject, busy, done, result_valid, s_ready;
  wire [3:0] result_code;
  wire [15:0] result_epoch, result_job_id, sink_epoch, sink_job_id, frame_take_id;
  wire [16:0] source_samples, result_samples, sink_samples, dac_index;
  wire [31:0] result_first_time, first_time_d;
  wire source_last_accepted, sink_ack, flush_complete, unknown, dac_running, dac_starting;
  wire dac_active, dac_take, dac_last, frame_take_valid, sink_last_consumed;
  integer sent = 0, received = 0;
  reg [31:0] observed_first;
  wire signed [15:0] s_i = job_id + sent[15:0];
  wire signed [15:0] s_q = ~s_i;
  wire s_last = sent == job_samples - 1;
  wire signed [15:0] dac_i, dac_q;
  wire dac_resetn;
  sle_phy_dac_stream dut (.*);
  sle_phy_dac_boundary boundary (
      .dac_clk(dac_clk),
      .resetn(resetn),
      .raw_reset(1'b0),
      .enable_mask(4'b0011),
      .valid_i(dac_tick),
      .valid_q(dac_tick),
      .stream_i(dac_i),
      .stream_q(dac_q),
      .stream_take(dac_take),
      .stream_active(dac_active),
      .stream_expect(dac_expect_sample),
      .profile_ok(dac_profile_ok),
      .underflow(underflow)
  );

  integer gate_ticks = 0, underruns = 0;
  always @(posedge s_clk) if (s_valid && s_ready) sent <= sent + 1;
  always @(posedge dac_clk) begin
    if (dac_active && dac_tick && job_gate && !received && now != job_gate_time) begin
      gate_ticks++;
      if ({dac_expect_sample, underflow} !== 2'b00) $fatal(1, "underflow before gate");
    end
    if (dac_running && dac_tick && !dut.fifo_d_valid) begin
      underruns++;
      if (underflow !== 1'b1) $fatal(1, "empty FIFO did not signal underflow");
    end else if (dac_resetn && underflow !== 1'b0) $fatal(1, "spurious underflow");
    if (frame_take_valid !== (dac_take && received == 0)) $fatal(1, "frame take");
    if (dac_take) begin
      if (!dac_tick || !dac_active || dac_index !== received[16:0] ||
                dac_running !== (received!=0) || dac_starting !== (received==0) ||
                dac_last !== (received==job_samples-1) || sink_epoch !== job_epoch ||
                sink_job_id !== job_id || frame_take_id !== job_frame_id ||
                dac_i !== (job_id + received[15:0]) || dac_q !== ~dac_i)
        $fatal(1, "sink data or ownership at %d", received);
      if (!received) begin
        if (job_gate && now !== job_gate_time) $fatal(1, "gate mismatch");
        observed_first = now;
      end
      received = received + 1;
    end else if ({dac_q, dac_i} !== 32'd0) $fatal(1, "nonzero idle IQ");
  end

  task start_job(input bit gated, input [31:0] target);
    wait (job_ready);
    @(negedge s_clk);
    job_gate = gated;
    job_gate_time = target;
    job_id = job_id + 1'b1;
    sent = 0;
    received = 0;
    job_begin = 1;
    s_valid = 1;
    @(negedge s_clk);
    job_begin = 0;
    if (!busy || job_reject) $fatal(1, "admission");
  endtask

  task result(input [3:0] code, input integer count);
    wait (job_ready);
    @(negedge s_clk);
    if (!result_valid || result_code !== code || result_job_id !== job_id ||
            result_epoch !== job_epoch || done !== (code==0) || unknown ||
            result_samples !== count[16:0] || received != count ||
            !sink_ack || !flush_complete || producer_cancel)
      $fatal(1, "result %d / %d", result_code, received);
    if (count && result_first_time !== observed_first) $fatal(1, "first time");
    s_valid = 0;
  endtask

  initial begin
    #100 resetn = 1;
    start_job(0, 0);
    result(0, 35);
    start_job(1, now + 100);
    result(0, 35);
    if (!gate_ticks) $fatal(1, "gate wait not exercised");
    // Stop producing after prefill and let the real FIFO drain mid-frame.
    start_job(0, 0);
    wait (sent == 20);
    @(negedge s_clk);
    s_valid = 0;
    result(3, 20);
    if (underruns != 1) $fatal(1, "expected one FIFO underrun");
    @(negedge dac_clk);
    now = 32'hffff_ff80;
    start_job(1, 32'h0000_0040);
    result(0, 35);
    // Across wrap, the high target is already in the past.
    start_job(1, 32'hffff_fff0);
    result(9, 0);
    start_job(1, now + 200);
    wait (dac_active);
    @(negedge s_clk);
    cancel = 1;
    @(negedge s_clk);
    cancel = 0;
    result(1, 0);
    start_job(0, 0);
    wait (received == 5);
    @(negedge dac_clk);
    tick_enable = 0;
    result(6, 5);
    tick_enable = 1;
    start_job(1, now + 400);
    wait (dac_active);
    @(negedge dac_clk);
    clock_run = 0;
    wait (unknown);
    if (job_ready || result_valid) $fatal(1, "stalled clock reported clean");
    clock_run = 1;
    result(7, 0);
    start_job(0, 0);
    result(0, 35);
    $display(
        "PASS dac_stream immediate gated underrun wrap late cancel cadence clock_stall recovery");
    $finish;
  end
  initial #300000 $fatal(1, "timeout");
endmodule

module tb_dac_stream_multirate;
  timeunit 1ns; timeprecision 1ps;
  reg [1:0] sample_profile = 0, fire_rate = 0;
  integer iq_file, profile, packet;
  reg s_clk = 0, dac_clk = 0;
  always #6 s_clk = ~s_clk;
  always begin
    #(sample_profile == 0 ? 62.5 : 15.625);
    dac_clk = ~dac_clk;
  end
  reg resetn = 1, dac_tick = 0;
  always @(negedge dac_clk) dac_tick <= ~dac_tick;
  reg job_begin = 0;
  reg [63:0] job_epoch = 1, job_id = 1;
  reg [16:0] job_samples = 0;
  wire job_ready, producer_cancel, job_reject, busy, result_valid, sink_ack, flush_complete;
  wire [3:0] result_code;
  wire [63:0] result_epoch, result_job_id;
  wire [16:0] result_samples, source_samples;
  wire source_last_accepted, sink_last_consumed, dac_take, dac_last;
  wire signed [15:0] dac_i, dac_q;
  wire [16:0] dac_index;
  wire [63:0] sink_epoch, sink_job_id;
  reg load_begin = 0, prepare = 0, fire = 0, byte_valid = 0;
  reg [10:0] load_length = 0;
  reg [ 7:0] byte_data = 0;
  reg [19:0] load_info = 0;
  reg [ 6:0] seed = 79;
  wire load_ready, byte_ready, loaded, prepare_ready, prepared, fire_ready;
  wire wave_valid, wave_ready, wave_last;
  wire signed [15:0] wave_i, wave_q;
  wire [17:0] wave_index;
  wire [31:0] tx_rejects;
  sle_phy_tx_frame_chain #(
      .DUAL_BANK(1),
      .MULTIRATE(1)
  ) tx (
      .clk(s_clk),
      .rst(!resetn),
      .cancel(producer_cancel),
      .abort_run(1'b0),
      .retain_prepared(1'b0),
      .load_begin(load_begin),
      .load_bank(load_length[0]),
      .load_ready(load_ready),
      .load_connect(1'b1),
      .load_length(load_length),
      .load_lid(24'h654321),
      .load_white_seed(seed),
      .load_crc32(1'b1),
      .load_crc_init(32'ha91234ef),
      .load_info(load_info),
      .s_valid(byte_valid),
      .s_ready(byte_ready),
      .s_byte(byte_data),
      .loaded(loaded),
      .prepare(prepare),
      .prepare_ready(prepare_ready),
      .fire(fire),
      .fire_bank(load_length[0]),
      .fire_rate(fire_rate),
      .fire_flip(1'b0),
      .fire_ready(fire_ready),
      .prepared(prepared),
      .m_valid(wave_valid),
      .m_ready(wave_ready),
      .m_i(wave_i),
      .m_q(wave_q),
      .m_last(wave_last),
      .m_index(wave_index),
      .frame_bit_count(),
      .config_reject(),
      .reject_count(tx_rejects)
  );
  sle_phy_dac_stream #(
      .TIME_WIDTH(64),
      .ID_WIDTH(64),
      .EPOCH_WIDTH(64),
      .FRAME_TAG(0)
  ) dut (
      .s_clk(s_clk),
      .dac_clk(dac_clk),
      .resetn(resetn),
      .job_begin(job_begin),
      .job_ready(job_ready),
      .job_epoch(job_epoch),
      .job_id(job_id),
      .job_frame_id(64'd0),
      .job_samples(job_samples),
      .source_profile_ok(1'b1),
      .job_gate(1'b0),
      .job_gate_time(64'd0),
      .now(64'd0),
      .now_valid(1'b0),
      .result_first_time(),
      .first_time_d(),
      .cancel(1'b0),
      .producer_cancel(producer_cancel),
      .job_reject(job_reject),
      .s_valid(wave_valid),
      .s_ready(wave_ready),
      .s_i(wave_i),
      .s_q(wave_q),
      .s_last(wave_last),
      .busy(busy),
      .done(),
      .result_valid(result_valid),
      .result_code(result_code),
      .result_epoch(result_epoch),
      .result_job_id(result_job_id),
      .result_samples(result_samples),
      .source_samples(source_samples),
      .source_last_accepted(source_last_accepted),
      .sink_ack(sink_ack),
      .flush_complete(flush_complete),
      .unknown(),
      .dac_tick(dac_tick),
      .dac_profile_ok(1'b1),
      .dac_i(dac_i),
      .dac_q(dac_q),
      .dac_take(dac_take),
      .frame_take_valid(),
      .frame_take_id(),
      .dac_last(dac_last),
      .dac_index(dac_index),
      .dac_active(),
      .dac_expect_sample(),
      .sink_samples(),
      .sink_last_consumed(sink_last_consumed),
      .sink_epoch(sink_epoch),
      .sink_job_id(sink_job_id)
  );
  reg [31:0] expected_iq[0:65943];
  integer produced = 0, consumed = 0, cycles = 0, successes = 0, rejects = 0;
  reg monitor = 0;
  always @(posedge s_clk) begin
    cycles = cycles + 1;
    if (monitor && wave_valid && wave_ready) begin
      if (wave_index !== produced[16:0] || produced >= job_samples)
        $fatal(1, "source identity/count");
      expected_iq[produced] = {wave_q, wave_i};
      produced = produced + 1;
    end
    #1;
    if (job_reject) rejects = rejects + 1;
    if (cycles > 2400000) $fatal(1, "source-cycle bound");
  end
  always @(posedge dac_clk) begin
    if (dac_take) begin
      if (!monitor || !dac_tick || consumed >= produced || dac_index !== consumed[16:0] ||
                {dac_q, dac_i} !== expected_iq[consumed] || dac_last !==
                (consumed == job_samples - 1) || sink_epoch !== job_epoch || sink_job_id !== job_id)
        $fatal(
            1,
            "DAC stream mismatch job=%0d index=%0d produced=%0d consumed=%0d",
            job_id,
            dac_index,
            produced,
            consumed
        );
      $fdisplay(iq_file, "%0d %0d", dac_i, dac_q);
      consumed = consumed + 1;
    end else if (dac_i !== 0 || dac_q !== 0) $fatal(1, "nonzero outside permitted consumption");
  end
  task idle_ready;
    integer n;
    begin
      n = 0;
      while (!job_ready && n < 2000) begin
        @(negedge s_clk);
        n = n + 1;
      end
      if (!job_ready || !sink_ack || !flush_complete || producer_cancel)
        $fatal(
            1,
            "flush not safely ready S=%0d D=%0d srst=%b drst=%b stop=%b/%b flush=%b/%b room=%h mvalid=%b empty=%b release=%b/%b heartbeat=%h"
                        ,
            dut.s_state,
            dut.d_state,
            dut.srstn,
            dut.drstn,
            dut.stop_req_s,
            dut.stop_ack_d,
            dut.flush_req_s,
            dut.flush_ack_d,
            dut.fifo_room,
            dut.fifo_d_valid,
            dut.fifo_d_empty,
            dut.fifo_s_release,
            dut.fifo_d_release,
            dut.probe_age_s
        );
    end
  endtask
  task prepare_frame(input integer len, input [63:0] ident);
    integer a, n;
    begin
      idle_ready();
      monitor = 0;
      load_length = len;
      load_info = (len << 9) | 20'h6a;
      if (len == 0) load_info[2] = 1;
      seed = ident[6:0] + 7'd70;
      @(negedge s_clk);
      load_begin = 1;
      #1;
      if (!load_ready) $fatal(1, "TX load not ready");
      @(negedge s_clk);
      load_begin = 0;
      for (a = 0; a < len; a = a + 1) begin
        byte_valid = 1;
        byte_data  = (a * 29 + len) & 255;
        @(posedge s_clk);
        if (!byte_ready) $fatal(1, "payload rejected");
        @(negedge s_clk);
      end
      byte_valid = 0;
      n = 0;
      while (!loaded && n < 80) begin
        @(negedge s_clk);
        n = n + 1;
      end
      if (!prepare_ready) $fatal(1, "TX not loaded");
      prepare = 1;
      @(negedge s_clk);
      prepare = 0;
      while (!prepared) @(negedge s_clk);
    end
  endtask
  task fire_frame(input integer len, input [63:0] ident);
    begin
      job_epoch = 64'h1234567800000001;
      job_id = ident;
      job_samples = len == 0 ? 64 : 96 + 8 * len;
      case (sample_profile)
        0: job_samples = 4 * job_samples + 56;
        1: job_samples = 8 * job_samples + 192;
        2: job_samples = 4 * job_samples + 176;
      endcase
      produced  = 0;
      consumed  = 0;
      monitor   = 1;
      job_begin = 1;
      @(negedge s_clk);
      job_begin = 0;
      if (!busy || job_ready || source_samples || source_last_accepted) $fatal(1, "job admission");
      fire = 1;
      #1;
      if (!fire_ready) $fatal(1, "TX FIRE not ready");
      @(negedge s_clk);
      fire = 0;
    end
  endtask
  task launch(input integer len, input [63:0] ident);
    begin
      prepare_frame(len, ident);
      fire_frame(len, ident);
    end
  endtask
  task finish_job;
    integer n;
    begin
      n = 0;
      while (!result_valid && n < 1800000) begin
        @(negedge s_clk);
        n = n + 1;
      end
      if (!result_valid || result_code !== 0 || result_epoch !== job_epoch ||
                result_job_id !== job_id || result_samples !== consumed[16:0] || !job_ready ||
                !flush_complete || !sink_ack)
        $fatal(
            1,
            "result code=%0d expected=%0d samples=%0d counted=%0d",
            result_code,
            0,
            result_samples,
            consumed
        );
      if (produced != job_samples || consumed != job_samples || !source_last_accepted ||
                    !sink_last_consumed)
        $fatal(1, "false completed frame");
      successes = successes + 1;
      $display("CASE dac_stream id=%0d result=%0d produced=%0d consumed=%0d", job_id, result_code,
               produced, consumed);
      monitor = 0;
      repeat (20) @(negedge s_clk);
    end
  endtask
  initial begin
    #1;
    resetn = 0;
    repeat (4) @(negedge dac_clk);
    resetn = 1;
    idle_ready();
    // All three profiles run on this same instance. A change on the live
    // FIRE input after admission must not affect the in-flight waveform.
    for (profile = 1; profile <= 3; profile = profile + 1) begin
      sample_profile = profile % 3;
      for (packet = 0; packet <= 1; packet = packet + 1) begin
        fire_rate = sample_profile;
        iq_file   = $fopen($sformatf("dac-%0d-%0d.iq", sample_profile, packet * 255), "w");
        if (!iq_file) $fatal(1, "open DAC IQ");
        launch(packet * 255, 1);
        fire_rate = 3;
        finish_job();
        $fclose(iq_file);
      end
    end
    if (tx_rejects || rejects || successes != 6) $fatal(1, "multirate job totals");
    $display("PASS multirate_dac");
    $finish;
  end
  initial begin
    #24000000;
    $fatal(1, "wall-clock simulation bound");
  end
endmodule
