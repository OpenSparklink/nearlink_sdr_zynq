// SPDX-License-Identifier: AGPL-3.0-only
module tb_ft2_tx #(
    parameter integer LONG_4M = 0
);
  reg clk = 0;
  always #6 clk = ~clk;
  reg rst = 1, cancel = 0, abort_run = 0, load_begin = 0, load_bank = 0;
  reg prepare = 0, fire = 0, fire_bank = 0, fire_flip = 0, s_valid = 0, m_ready = 0;
  reg [10:0] load_length;
  reg [ 1:0] rate;
  initial if (!$value$plusargs("RATE=%d", rate)) rate = 1;
  wire load_factory = 1'b0;
  wire [6:0] load_white_seed = LONG_4M && !fire ? 7'h41 : 7'h57;
  wire load_pilot4 = $test$plusargs("PILOT4");
  reg [7:0] s_byte, wire_bytes[0:2046];
  wire [19:0] load_info = {load_length, 5'b0, 1'b1, (load_length == 0), 2'b0};
  wire load_ready, s_ready, loaded, prepare_ready, fire_ready, busy, config_reject, m_valid, m_last;
  wire [ 1:0] prepared_banks;
  wire [16:0] load_samples;
  wire signed [15:0] m_i, m_q;
  sle_phy_ft2_tx #(
      .LONG_4M(LONG_4M),
      .SEED_ON_FIRE(LONG_4M)
  ) dut (
      .load_connect(1'b1),
      .load_crc32(1'b0),
      .load_lid(24'h27415d),
      .load_crc_init(24'h1256ba),
      .retain_prepared(1'b1),
      .*
  );
  integer cycles = 0, samples = 0, prep_time, fire_time, fd, expected, i, first_time;
  string input_path, output_path;
  reg reject_test = 0;
  reg [1:0] saved_rate;
  reg [10:0] saved_length;
  always @(posedge clk) begin
    cycles <= cycles + 1;
    if (cycles > 250000 || (config_reject && !reject_test)) $fatal(1, "time/reject");
    if (m_valid && m_ready) begin
      if (samples == 0) first_time = cycles;
      if (m_last !== (samples == expected - 1)) $fatal(1, "m_last %d/%d", samples, expected);
      $fdisplay(fd, "%0d %0d", m_i, m_q);
      samples <= samples + 1;
    end
  end
  task send_frame(input bit flip);
    begin
      samples = 0;
      if (flip) fd = $fopen({output_path, ".flip"}, "w");
      else fd = $fopen(output_path, "w");
      fire_bank = load_bank;
      fire_flip = flip;
      #1;
      if (!fire_ready) $fatal(1, "fire refused");
      fire = 1;
      fire_time = cycles;
      @(negedge clk);
      fire = 0;
      while (samples < expected) begin
        m_ready = (cycles % 53 < 31);  // exercise waveform output holding
        @(negedge clk);
      end
      m_ready = 0;
      $fclose(fd);
      $display("wire=%0d flip=%0d samples=%0d fire_to_first=%0d", load_length, flip, samples,
               first_time - fire_time);
    end
  endtask
  initial begin
    if ($value$plusargs("LAYOUT=%s", output_path)) begin
      fd = $fopen(output_path, "w");
      // load_samples belongs to an accepted descriptor, including length zero.
      repeat (3) @(negedge clk);
      rst = 0;
      load_begin = 1;
      for (i = 0; i < (LONG_4M ? 2048 : 256); i = i + 1) begin
        load_length = i;
        @(posedge clk);
        if (!load_ready) $fatal(1, "layout descriptor %0d refused", i);
        @(negedge clk);
        $fdisplay(fd, "%0d %0d %0d %0d %0d %0d", dut.n1024, dut.n512, dut.n256, dut.n128, dut.n64,
                  load_samples);
      end
      $fclose(fd);
      // The wide configuration accepts lengths above 255 only at 4M.
      reject_test = 1;
      rate = LONG_4M ? 1 : 2;
      load_length = 256;
      @(negedge clk);
      load_begin = 0;
      #1;
      if (config_reject !== 1 || prepare_ready || s_ready) $fatal(1, "oversize accepted");
      $finish;
    end
    if (!$value$plusargs("LENGTH=%d", load_length) || !$value$plusargs("OUT=%s", output_path))
      $fatal;
    if (load_length != 0) begin
      if (!$value$plusargs("BYTES=%s", input_path)) $fatal;
      $readmemh(input_path, wire_bytes, 0, load_length - 1);
    end
    repeat (3) @(negedge clk);
    rst = 0;
    load_bank = 1;
    load_begin = 1;
    @(negedge clk);
    load_begin = 0;
    #1;
    expected = load_samples;
    for (i = 0; i < load_length; i = i + 1) begin
      if (!s_ready) $fatal;
      s_valid = 1;
      s_byte  = wire_bytes[i];
      @(negedge clk);
    end
    s_valid = 0;
    while (!prepare_ready) @(negedge clk);
    prepare   = 1;
    prep_time = cycles;
    @(negedge clk);
    prepare = 0;
    while (!prepared_banks[load_bank]) @(negedge clk);
    $display("prepare_to_sealed=%0d", cycles - prep_time);
    // Seal a different preamble size in the other bank before replaying
    // the original. A single live header offset would now select body bits.
    saved_rate = rate;
    saved_length = load_length;
    rate = rate == 0 ? 1 : 0;
    load_length = 0;
    load_bank = 0;
    load_begin = 1;
    @(negedge clk);
    load_begin = 0;
    while (!prepare_ready) @(negedge clk);
    prepare = 1;
    @(negedge clk);
    prepare = 0;
    while (!prepared_banks[0]) @(negedge clk);
    if (prepared_banks !== 3) $fatal(1, "bank lost");
    load_bank = 1;
    load_length = saved_length;
    rate = saved_rate;
    if (LONG_4M) begin
      // A long waveform takes up to 14k symbols per FIRE. Run each
      // variant independently under the same watchdog.
      send_frame($test$plusargs("FLIP"));
    end else begin
      send_frame(0);
      send_frame(1);
    end
    $finish;
  end
endmodule
