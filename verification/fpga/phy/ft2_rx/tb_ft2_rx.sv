// SPDX-License-Identifier: AGPL-3.0-only
// Keep a long A2 snapshot pinned while another frame completes, then release
// it and publish the short packet from the other payload bank.
module tb_ft2_rx;
  reg clk = 0, rst = 1, s_valid = 0, frame_pop = 0, a2_mode = 0;
  always #5 clk = !clk;
  reg signed [15:0] s_i, s_q;
  reg [63:0] s_sample = 0, cfg_sync_word;
  reg  [ 5:0] cfg_slot;
  reg  [23:0] cfg_crc_init;
  reg  [ 7:0] rd_addr = 0;
  wire [ 7:0] rd_data;
  wire frame_valid, frame_a2, candidate_start, candidate_abort, frame_done, crc24_ok;
  wire [35:0] frame_header;
  wire [63:0] frame_sync_sample, frame_last_sample;
  wire [31:0] header_errors, data_errors, dropped_frames;
  sle_phy_ft2_rx_shared dut (
      .enable(1'b1),
      .cancel(1'b0),
      .rate(2'd1),
      .pilot4(1'b0),
      .no_data_pilot(1'b0),
      .clk(clk),
      .rst(rst),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .s_sample(s_sample),
      .a2_mode(a2_mode),
      .cfg_sync_word(cfg_sync_word),
      .cfg_slot(cfg_slot),
      .cfg_crc_init(cfg_crc_init),
      .frame_pop(frame_pop),
      .rd_addr(rd_addr),
      .rd_data(rd_data),
      .frame_valid(frame_valid),
      .frame_a2(frame_a2),
      .frame_header(frame_header),
      .frame_sync_sample(frame_sync_sample),
      .frame_last_sample(frame_last_sample),
      .candidate_start(candidate_start),
      .candidate_abort(candidate_abort),
      .frame_done(frame_done),
      .crc24_ok(crc24_ok),
      .header_errors(header_errors),
      .data_errors(data_errors),
      .dropped_frames(dropped_frames)
  );

  integer starts = 0, completions = 0;
  reg [7:0] expected[0:254];
  reg [63:0] saved_sync, saved_last;
  always @(negedge clk) begin
    if (candidate_start) starts = starts + 1;
    if (frame_done) begin
      if (!crc24_ok) $fatal(1, "bad body CRC");
      completions = completions + 1;
    end
    if (candidate_abort || {header_errors, data_errors, dropped_frames} !== 96'd0)
      $fatal(1, "abort or obsolete counters");
  end

  task play(input string path, input integer count);
    integer fd;
    reg [31:0] word_in;
    begin
      fd = $fopen(path, "rb");
      if (!fd) $fatal(1, "IQ open");
      while ($fread(
          word_in, fd
      ) == 4) begin
        s_valid = 1;
        s_i = {word_in[23:16], word_in[31:24]};
        s_q = {word_in[7:0], word_in[15:8]};
        @(negedge clk);
        s_sample = s_sample + 1;
        s_valid  = 0;
        repeat (3) @(negedge clk);
      end
      $fclose(fd);
      repeat (7000) @(negedge clk);
      if (starts != count || completions != count || frame_valid !== (count != 0))
        $fatal(1, "starts=%0d completions=%0d valid=%b", starts, completions, frame_valid);
    end
  endtask

  task verify(input integer length);
    begin
      if (!frame_a2 || frame_header !== ((length << 17) | 36'h806))
        $fatal(1, "snapshot header %h", frame_header);
      for (integer i = 0; i < length; i = i + 1) begin
        rd_addr = i;
        @(negedge clk);
        if (!frame_valid || rd_data !== expected[i]) $fatal(1, "snapshot byte %0d", i);
      end
    end
  endtask

  initial begin
    if (!$value$plusargs(
            "SYNC=%h", cfg_sync_word
        ) || !$value$plusargs(
            "SLOT=%h", cfg_slot
        ) || !$value$plusargs(
            "INIT=%h", cfg_crc_init
        ))
      $fatal;
    repeat (4) @(negedge clk);
    rst = 0;
    play("short.iq16", 0);
    a2_mode = 1;
    $readmemh("long.mem", expected);
    play("long.iq16", 1);
    verify(255);
    saved_sync = frame_sync_sample;
    saved_last = frame_last_sample;
    play("short.iq16", 2);
    if (frame_sync_sample !== saved_sync || frame_last_sample !== saved_last)
      $fatal(1, "unread timestamps changed");
    verify(255);
    frame_pop = 1;
    @(negedge clk);
    frame_pop = 0;
    if (frame_valid) $fatal(1, "pop failed");
    $readmemh("short.mem", expected, 0, 12);
    play("short.iq16", 3);
    verify(13);
    if (frame_sync_sample <= saved_last) $fatal(1, "stale sync");
    $display("PASS inactive profile, pinned A2 payload and metadata, pop and republish");
    $finish;
  end
endmodule
