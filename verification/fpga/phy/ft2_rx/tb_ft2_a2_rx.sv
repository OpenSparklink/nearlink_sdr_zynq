// SPDX-License-Identifier: AGPL-3.0-only
module tb_ft2_a2_rx;
  reg clk = 0, rst = 1, load = 0, enable = 0, cancel = 0, s_valid = 0;
  always #5 clk = !clk;
  reg [23:0] lid, cfg_crc_init;
  reg [1:0] rate;
  initial if (!$value$plusargs("RATE=%d", rate)) rate = 1;
  reg [5:0] cfg_slot;
  wire sync_ready;
  wire [63:0] cfg_sync_word;
  sle_phy_ft2_sync setup_sync (
      .clk  (clk),
      .rst  (rst),
      .load (load),
      .lid  (lid),
      .valid(sync_ready),
      .word (cfg_sync_word)
  );
  localparam [63:0] BASE = 64'h0000_0003_ffff_fe70;
  reg [63:0] s_sample = BASE;
  reg signed [15:0] s_i, s_q;
  wire candidate_busy, candidate_start, candidate_abort, header_valid, wire_valid, air_end_valid;
  reg frame_pop = 0;
  reg [7:0] rd_addr = 0;
  wire frame_valid, frame_a2;
  wire [ 7:0] rd_data;
  wire [35:0] frame_header;
  wire [63:0] frame_sync_sample, frame_last_sample;
  wire frame_done, crc24_present, crc24_ok;
  wire [23:0] crc24_remainder;
  wire [7:0] header_lqi, wire_index, wire_data;
  wire [19:0] header_info;
  wire [63:0] a2_sync_sample, a2_last_sample;
  wire [31:0] header_errors, data_errors, dropped_frames;
  sle_phy_ft2_rx_shared dut (
      .clk(clk),
      .rst(rst),
      .enable(enable),
      .cancel(cancel),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .s_sample(s_sample),
      .a2_mode(1'b1),
      .rate(rate),
      .pilot4($test$plusargs("PILOT4") != 0),
      .no_data_pilot($test$plusargs("NOPILOT") != 0),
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
      .candidate_busy(candidate_busy),
      .candidate_start(candidate_start),
      .candidate_abort(candidate_abort),
      .header_valid(header_valid),
      .wire_valid(wire_valid),
      .wire_data(wire_data),
      .wire_index(wire_index),
      .air_end_valid(air_end_valid),
      .frame_done(frame_done),
      .crc24_present(crc24_present),
      .crc24_ok(crc24_ok),
      .crc24_remainder(crc24_remainder),
      .header_lqi(header_lqi),
      .header_info(header_info),
      .a2_sync_sample(a2_sync_sample),
      .a2_last_sample(a2_last_sample),
      .header_errors(header_errors),
      .data_errors(data_errors),
      .dropped_frames(dropped_frames)
  );
  integer
      cycle = 0,
      sample_cycles[0:16383],
      bytes = 0,
      heads = 0,
      ends = 0,
      dones = 0,
      starts = 0,
      aborts = 0;
  integer gap, length, symbols, status, anchor, anchor_tolerance, bad_headers = 0;
  reg [19:0] info;
  reg [7:0] mcs;
  reg [7:0] expected[0:254];
  reg [63:0] expected_sync;
  reg [31:0] iq;
  integer fd, count = 0, i;
  // Check the front-end interface before any dewhitening or SC correction.
  // Header rejection may follow speculative body LLRs. Cancellation can
  // truncate a field, while accepted packets must finish both fields.
  integer coded, received = 0;
  reg air[0:4159];
  bit acquired = 0;
  always @(negedge clk) begin
    if (rst || cancel) acquired = 0;
    else begin
      if (dut.frame_start) begin
        if (acquired) $fatal(1, "overlapping sync");
        acquired = 1;
        received = 0;
      end
      // Empty A2 has no payload. Ignore speculative post-header samples
      // until the decoder confirms the empty flag and cancels the front end.
      if (dut.soft_valid && !(coded == 64 && dut.soft_payload)) begin
        if (!acquired || received >= coded) $fatal(1, "LLR outside candidate %0d", received);
        if (dut.soft_payload !== (received >= 64) ||
            dut.front.llr_first !== (received == 0 || received == 64) ||
            dut.soft_last !== (received == 63 || received == coded-1))
          $fatal(1, "LLR boundary at %0d of %0d", received, coded);
        if (dut.soft_bit[7] !== air[received])
          $fatal(1, "LLR sign at %0d of %0d", received, coded);
        received = received + 1;
      end
      if (frame_done && received != coded)
        $fatal(1, "incomplete LLR fields %0d of %0d", received, coded);
    end
  end
  string path;
  always @(posedge clk) begin
    cycle = cycle + 1;
    if (!rst && dut.reject_header) bad_headers = bad_headers + 1;
    if (s_valid) sample_cycles[s_sample[13:0]] = cycle;
  end
  always @(negedge clk) begin
    if (!rst && {header_errors, data_errors, dropped_frames} !== 96'd0)
      $fatal(1, "passive counters active");
    if (dut.reject_header && status != 2) $fatal(1, "unexpected header rejection");
    if (candidate_start) starts = starts + 1;
    if (candidate_abort) aborts = aborts + 1;
    if (header_valid) begin
      heads = heads + 1;
      if(header_lqi!==mcs || header_info!==info || starts!=1 ||
         a2_sync_sample<BASE+anchor-anchor_tolerance || a2_sync_sample>BASE+anchor+anchor_tolerance)
        $fatal(1, "header info=%h sync=%d", header_info, a2_sync_sample - BASE);
    end
    if (wire_valid) begin
      if(heads!=1 || dones!=0 || bytes>=length || wire_index!==bytes[7:0] ||
         wire_data!==expected[bytes])
        $fatal(1, "wire[%d]=%h expected %h", wire_index, wire_data, expected[bytes]);
      bytes = bytes + 1;
    end
    if (air_end_valid) begin
      ends = ends + 1;
      if(heads!=1 || a2_last_sample-a2_sync_sample!=(symbols-(10 << rate)-1)*(16 >> rate) ||
         a2_last_sample>s_sample || sample_cycles[a2_last_sample[13:0]]<=0)
        $fatal(
            1,
            "invalid physical endpoint sync=%d last=%d",
            a2_sync_sample - BASE,
            a2_last_sample - BASE
        );
    end
    if (frame_done) begin
      dones = dones + 1;
      if(ends!=1 || bytes!=length || (crc24_present!==(length!=0)) ||
         crc24_ok!==(length!=0 && status==1) || (crc24_present && ((crc24_remainder==0)!==crc24_ok)))
        $fatal(
            1,
            "terminal bytes=%d present=%b crc=%b remainder=%h",
            bytes,
            crc24_present,
            crc24_ok,
            crc24_remainder
        );
      $display(
          "length=%0d sync=%0d last=%0d terminal_cycles_after_last=%0d crc_present=%b crc_ok=%b",
          length, a2_sync_sample - BASE, a2_last_sample - BASE,
          cycle - sample_cycles[a2_last_sample[13:0]], crc24_present, crc24_ok);
    end
  end
  initial begin
    if (!$value$plusargs("CODED=%d", coded) || coded < 64 || coded > 4160) $fatal;
    $readmemb("coded.mem", air, 0, coded-1);
    if (!$value$plusargs("MCS=%d", mcs)) $fatal;
    if (!$value$plusargs("IQ=%s", path)) $fatal;
    fd = $fopen(path, "rb");
    if (!fd || !$value$plusargs(
            "LENGTH=%d", length
        ) || !$value$plusargs(
            "SYMBOLS=%d", symbols
        ) || !$value$plusargs(
            "LID=%h", lid
        ) || !$value$plusargs(
            "SLOT=%h", cfg_slot
        ) || !$value$plusargs(
            "INIT=%h", cfg_crc_init
        ) || !$value$plusargs(
            "INFO=%h", info
        ) || !$value$plusargs(
            "SYNC=%h", expected_sync
        ) || !$value$plusargs(
            "STATUS=%d", status
        ))
      $fatal;
    if (!$value$plusargs("GAP=%d", gap)) gap = 3;
    if (!$value$plusargs("ANCHOR=%d", anchor)) anchor = 240;
    if (!$value$plusargs("TOL=%d", anchor_tolerance)) anchor_tolerance = 1;
    if (length != 0) begin
      if (!$value$plusargs("WIRE=%s", path)) $fatal;
      $readmemh(path, expected, 0, length - 1);
    end
    repeat (3) @(posedge clk);
    #1 rst = 0;
    load = 1;
    @(posedge clk);
    #1 load = 0;
    wait (sync_ready);
    #1;
    if (cfg_sync_word !== expected_sync) $fatal(1, "BCH sync %h", cfg_sync_word);
    enable = 1;
    while ($fread(
        iq, fd
    ) == 4) begin
      s_valid = 0;
      repeat (gap) @(posedge clk);
      #1;
      s_valid = 1;
      s_sample = BASE + count;
      s_i = {iq[23:16], iq[31:24]};
      s_q = {iq[7:0], iq[15:8]};
      count = count + 1;
      @(posedge clk);
      #1;
    end
    s_valid = 0;
    repeat (7000) @(posedge clk);
    #1;
    if (status == 3) begin
      if (!candidate_busy) $fatal(1, "truncated candidate lost without abort");
      cancel = 1;
      @(posedge clk);
      #1 cancel = 0;
      @(posedge clk);
      #1;
    end
    if(starts!=1 || candidate_busy || dropped_frames!==0 ||
       heads!=(status!=2) || dones!=(status<2) || ends!=(status<2) ||
       aborts!=(status>=2) || bad_headers!=(status==2))
      $fatal(
          1,
          "starts=%d heads=%d ends=%d dones=%d aborts=%d errs=%d/%d",
          starts,
          heads,
          ends,
          dones,
          aborts,
          header_errors,
          data_errors
      );
    if (frame_valid !== (status == 1)) $fatal(1, "snapshot valid %b", frame_valid);
    if (frame_valid) begin
      if (!frame_a2 || frame_header !== {8'd0,info,mcs} || frame_sync_sample !== a2_sync_sample ||
          frame_last_sample !== a2_last_sample)
        $fatal(1, "snapshot metadata");
      for (i = 0; i < length; i = i + 1) begin
        rd_addr = i;
        @(posedge clk);
        #1;
        if (!frame_valid || rd_data !== expected[i]) $fatal(1, "snapshot byte %d", i);
      end
      frame_pop = 1;
      @(posedge clk);
      #1;
      if (frame_valid) $fatal(1, "pop did not release snapshot");
    end
    $display("PASS length=%0d samples=%0d gap=%0d", length, count, gap);
    $finish;
  end
endmodule
