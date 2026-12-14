// SPDX-License-Identifier: AGPL-3.0-only
module tb_reply_exec;
  parameter integer TAIL = 512;
  localparam [63:0] AGE_BOUNDARY = 64'h110000000 + TAIL;
  reg clk = 0, rst = 1, cfg_load = 0, s_valid = 0, s_bit = 0, s_discontinuity = 0;
  always #5 clk = !clk;
  reg  [63:0] s_sample = 0;
  wire [31:0] now32 = s_sample[31:0];
  reg  [31:0] source_base32 = 0;
  wire [31:0] abs_now32 = source_base32 + now32;
  reg hold_after_data = 0, wide_crc = 0, ft2_test = 0, ft1_1m_16 = 0;
  wire [1:0] ft1_rate = ft1_1m_16 ? 2'd3 : 2'd0;
  reg [ 1:0] ft2_rate = 2;
  reg [31:0] ft2_last = 800256;
  localparam [31:0] FT2_SYNC = 800000;
  reg [1:0] rx_reservation_ok = 2'b01;
  reg signed [31:0] arm_comp = 0;
  reg arm_load = 0, arm_cancel = 0, arm_mode_slot = 0, lmac_enable = 0, lmac_commit = 0;
  reg tx_reply_take = 0, tx_other_take = 0, arm_allow_self = 0;
  reg [31:0] arm_win_lo32, arm_win_hi32;
  reg [151:0] lmac_context = 0;
  wire frame_valid, cfg_valid, agg_hdr_valid, agg_body_valid, rx_groups_drained, groups_drained;
  wire [63:0] frame_sample;
  wire [3:0] agg_hdr_lanes, agg_hdr_agree_lanes, agg_hdr_within24_lanes;
  wire [3:0] agg_body_ok_lanes, agg_body_fail_lanes, agg_body_trunc_lanes, transport_publish_valid;
  wire [31:0] agg_hdr_sync32, agg_body_sync32;
  wire [19:0] agg_hdr_info, agg_body_info;
  wire [23:0] agg_body_sync_low, agg_terminal_low, transport_publish_allow;
  wire fire_toggle, fire_bank, fire_flip, done_toggle, rx_failed, rx_failure_crc;
  wire [31:0] fire_time32, last_anchor32;
  wire [23:0] rx_failure_terminal_low;
  wire [19:0] last_info;
  wire signed [5:0] last_body_delta;
  wire [7:0] fire_tag, done_tag;
  wire [3:0] result, done_code;
  wire [2:0] state, arm_error;
  sle_phy_frame_rx #(
      .REPLY_ADMISSION(1),
      .RX_RESERVATIONS(1),
      .GROUP_AGGREGATE (1),
      .MULTIRATE(1)
  ) rx (
      .clk(clk),
      .rst(rst),
      .cfg_load(cfg_load),
      .cancel(1'b0),
      .stream_release(1'b0),
      .rd_clk(clk),
      .payload_rd_en(1'b0),
      .payload_rd_phase(2'd0),
      .payload_hold(4'd0),
      .admission(1'b1),
      .cfg_rate(ft1_rate),
      .cfg_factory(1'b0),
      .cfg_seed(wide_crc ? 7'd91 : 7'd77),
      .cfg_connect(1'b1),
      .cfg_lid(wide_crc ? 24'h123456 : 24'h66a275),
      .cfg_crc32(wide_crc),
      .cfg_crc_init(wide_crc ? 32'hd3a51234 : 32'ha1551234),
      .cfg_valid(cfg_valid),
      .s_valid(s_valid),
      .s_bit(s_bit),
      .s_sample(ft1_1m_16 ? {2'b0, s_sample[63:2]} : s_sample),
      .s_discontinuity(s_discontinuity),
      .source_now(s_sample),
      .soft_sync(1'b0),
      .soft_sync_sample(64'd0),
      .frame_valid(frame_valid),
      .frame_ready(1'b1),
      .frame_sample(frame_sample),
      .rd_addr(11'd0),
      .reply_publish_valid(4'd0),
      .reply_publish_allow(200'd0),
      .groups_drained(groups_drained),
      .transport_publish_valid(transport_publish_valid),
      .transport_publish_allow(transport_publish_allow),
      .agg_hdr_valid(agg_hdr_valid),
      .agg_hdr_lanes(agg_hdr_lanes),
      .agg_hdr_agree_lanes(agg_hdr_agree_lanes),
      .agg_hdr_within24_lanes(agg_hdr_within24_lanes),
      .agg_hdr_sync32(agg_hdr_sync32),
      .agg_hdr_info(agg_hdr_info),
      .agg_body_valid(agg_body_valid),
      .agg_body_ok_lanes(agg_body_ok_lanes),
      .agg_body_fail_lanes(agg_body_fail_lanes),
      .agg_body_trunc_lanes(agg_body_trunc_lanes),
      .agg_body_sync32(agg_body_sync32),
      .agg_body_info(agg_body_info),
      .agg_body_sync_low(agg_body_sync_low),
      .agg_terminal_low(agg_terminal_low)
  );
  sle_phy_reply_exec #(
      .SELF_MASK_TAIL_PAIRS(TAIL),
      .MULTIRATE(1),
      .FT2_ENABLE(1)
  ) executor (
      .ft2(ft2_test),
      .ft2_pilot4(1'b0),
      .ft2_last_center(ft2_last),
      .rate(ft2_test ? ft2_rate : ft1_rate),
      .arm_epoch(16'd1),
      .epoch(16'd1),
      .epoch_valid(1'b1),
      .now_valid(1'b1),
      .abs_valid(1'b1),
      .arm_pre(ft2_test ? 16'd160 : ft1_1m_16 ? 16'd128 : 16'd32),
      .arm_ifs(ft2_test || ft1_1m_16 ? 16'd2000 : 16'd500),
      .arm_slot(ft2_test ? 16'd2000 : ft1_1m_16 ? 16'd1600 : 16'd100),
      .arm_comp(arm_comp),
      .arm_crc32(wide_crc),
      .arm_e(1'b1),
      .arm_peer_nesn(1'b1),
      .arm_token(4'd6),
      .arm_tag(8'h35),
      .lmac_reply_nesn(1'b1),
      .lmac_prepared_nesn(2'd0),
      .lmac_reply_bank(1'b1),
      .rx_retained_mode(1'b1),
      .tx_reply_busy(1'b0),
      .*
  );

  // Fixed on-wire oracle vectors (LSB first), polynomial CRC and whitening
  // checked independently by frame_rx/check_frame_rx.py.
  localparam [0:95] DATA_BITS=96'b010100100011010101110010001110001101010000011111010111001110110101100111001110111100010110101010;
  localparam [0:103] WIDE_BITS = 104'b01100011001011110011100110011000111111010110001000000100010110000101011110010011000101001010110000010001;
  localparam [0:63] EMPTY_BITS=64'b0101001000110101011100100011100011110100010111110101010001111100;
  integer records, failed, empty_beats, revokes;
  reg [ 3:0] truncated;
  reg [15:0] published_seq;
  reg [63:0] published;
  reg [23:0] failure_sample;
  always @(posedge clk) begin
    if (rst) begin
      records = 0;
      failed = 0;
      truncated = 0;
      empty_beats = 0;
      revokes = 0;
    end else begin
      if (agg_body_valid) truncated = truncated | agg_body_trunc_lanes;
      if (frame_valid) begin
        published_seq = rx.publish_group[rx.frame_phase*16+:16];
        records = records + 1;
        published = frame_sample;
      end
      if (rx_failed) begin
        failed = failed + 1;
        failure_sample = rx_failure_terminal_low;
      end
      if (|(agg_hdr_lanes & agg_body_ok_lanes)) empty_beats = empty_beats + 1;
      if (|(transport_publish_valid & rx.publish_allowed & ~transport_publish_allow[3:0]))
        revokes = revokes + 1;
    end
  end
  task tick;
    @(negedge clk);
  endtask
  task setup(input [63:0] first);
    begin
      rst = 1;
      cfg_load = 0;
      arm_load = 0;
      arm_cancel = 0;
      s_valid = 0;
      tx_reply_take = 0;
      tx_other_take = 0;
      lmac_enable = 0;
      arm_mode_slot = 0;
      arm_comp = 0;
      hold_after_data = 0;
      s_sample = first;
      arm_win_lo32 = first[31:0] - 4;
      arm_win_hi32 = first[31:0] + 64;
      repeat (3) tick();
      rst = 0;
      cfg_load = 1;
      tick();
      cfg_load = 0;
      repeat (65) tick();
      if (!cfg_valid) $fatal(1, "configuration");
    end
  endtask
  task arm;
    begin
      arm_load = 1;
      tick();
      arm_load = 0;
      if (state !== 1 || arm_error !== 0) $fatal(1, "ARM state=%d error=%d", state, arm_error);
    end
  endtask
  // Shift the nonzero phases by one symbol for a late ARM, or corrupt
  // only selected terminal CRC bits. Each cycle still has one real sample.
  task packet(input [63:0] first, input empty, input [3:0] corrupt, input late_arm);
    integer i, phase, index, length;
    begin
      length = empty ? 64 : wide_crc ? 104 : 96;
      for (i = 0; i < 4 * length + (hold_after_data ? 0 : 12); i = i + 1) begin
        s_sample = first + (ft1_1m_16 ? 4 * i : i);
        phase = i % 4;
        index = i / 4 - (late_arm && phase != 0);
        s_valid = 1;
        s_bit = index >= 0 && index < length ? (empty ? EMPTY_BITS[index] : wide_crc ? WIDE_BITS[index] : DATA_BITS[index]) : 0;
        if (index == length - 1 && corrupt[phase]) s_bit = !s_bit;
        arm_load = late_arm && i == 255;
        tick();
      end
      arm_load = 0;
      s_valid  = 0;
      repeat (15) tick();
    end
  endtask
  task check_fire(input [31:0] anchor, target, input flip, input [5:0] delta);
    if ({state,fire_tag,fire_toggle,fire_flip,fire_time32,last_anchor32,last_body_delta}
         !== {3'd4,8'h35,1'b1,flip,target,anchor,delta})
      $fatal(
          1,
          "fire state=%d anchor=%h target=%h flip=%b delta=%d",
          state,
          last_anchor32,
          fire_time32,
          fire_flip,
          last_body_delta
      );
  endtask

  reg [19:0] data_info;
  task ft2_data_reply(input [1:0] rate_id, input [10:0] length, input integer last_center_delta,
                      input integer slots, input integer dac_comp);
    setup(FT2_SYNC);
    ft2_test = 1;
    ft2_rate = rate_id;
    ft2_last = FT2_SYNC + last_center_delta;
    data_info = {length, 9'h018};
    arm_comp = dac_comp;
    arm_mode_slot = 1;
    arm();
    s_sample = FT2_SYNC + 500;
    repeat (4) tick();
    force agg_hdr_valid = 1;
    force agg_hdr_lanes = 1;
    force agg_hdr_agree_lanes = 1;
    force agg_hdr_within24_lanes = 1;
    force agg_hdr_sync32 = FT2_SYNC;
    force agg_hdr_info = data_info;
    force agg_body_sync_low = FT2_SYNC & 63;
    tick();
    release agg_hdr_valid;
    release agg_hdr_lanes;
    release agg_hdr_agree_lanes;
    release agg_hdr_within24_lanes;
    release agg_hdr_sync32;
    release agg_hdr_info;
    repeat (3) tick();
    s_sample = ft2_last + 100;
    repeat (4) tick();
    force agg_body_valid = 1;
    force agg_body_info = data_info;
    force agg_body_sync32 = FT2_SYNC;
    force agg_body_ok_lanes = 1;
    tick();
    release agg_body_valid;
    release agg_body_info;
    release agg_body_sync32;
    release agg_body_ok_lanes;
    release agg_body_sync_low;
    repeat (24) tick();
    check_fire(FT2_SYNC, FT2_SYNC - 160 + dac_comp + slots * 2000, 1, 0);
  endtask

  integer sample_index;
  initial begin
    setup(100);
    if (TAIL < 0) begin
      tx_reply_take = 1;
      tick();
      tx_reply_take = 0;
      s_sample = 32'h20000000;
      tick();
      arm_load = 1;
      tick();
      arm_load = 0;
      if (state !== 5 || arm_error !== 5 || done_toggle !== 0) $fatal(1, "unknown-tail ARM");
      tick();
      if (done_toggle !== 1 || done_code !== 8 || done_tag !== 8'h35)
        $fatal(1, "unknown tail must stay closed");
      $display("PASS reply_exec unknown tail");
      $finish;
    end

    arm();
    packet(100, 0, 4'b0001, 0);
    check_fire(100, 984, 1, 1);
    if (records != 1 || published != 101 || !rx_groups_drained || !groups_drained)
      $fatal(1, "staggered publication %d @%d", records, published);

    setup(100);
    arm_win_lo32 = 105;
    packet(100, 1, 0, 1);
    check_fire(105, 861, 0, 0);
    if (records != 1 || published != 105 || empty_beats != 4 || revokes != 1)
      $fatal(
          1,
          "late ARM records=%d sample=%d co-pulses=%d revokes=%d",
          records,
          published,
          empty_beats,
          revokes
      );

    setup(100);
    arm();
    packet(100, 0, 4'b1111, 0);
    check_fire(100, 984, 0, 0);
    if (records != 0 || failed != 1 || !rx_failure_crc || failure_sample != 483)
      $fatal(1, "CRC terminal failed=%d sample=%d", failed, failure_sample);

    setup(100);
    arm_mode_slot = 1;
    lmac_enable   = 1;
    arm();
    packet(100, 0, 0, 0);
    if (state !== 6 || fire_toggle !== 0 || fire_time32 !== 1068)
      $fatal(1, "owner wait / slot round");
    lmac_context = {{48'h1234_5678_9abc, 16'd2}, 4'd6, 64'd100, 20'h27a};
    lmac_commit  = 1;
    tick();
    if (fire_toggle !== 0 || state !== 6) $fatal(1, "wrong low epoch");
    lmac_context = {{48'h1234_5678_9abc, 16'd1}, 4'd5, 64'd100, 20'h27a};
    tick();
    if (fire_toggle !== 0 || state !== 6) $fatal(1, "stale owner");
    lmac_context[87:84] = 6;
    tick();
    lmac_commit = 0;
    check_fire(100, 1068, 1, 0);
    if (!fire_bank) $fatal(1, "owner bank");

    wide_crc = 1;
    setup(100);
    rx_reservation_ok = 0;
    arm();
    rx_reservation_ok = 1;
    packet(100, 0, 0, 0);
    check_fire(100, 1016, 0, 0);
    if (records != 1 || published != 100) $fatal(1, "CRC32 publication");
    wide_crc = 0;

    // Hold now at the final CRC sample (483). The uncompensated target
    // is 984, so these descriptors hit the exact signed modular time limits.
    setup(100);
    hold_after_data = 1;
    arm_comp = 65035;
    arm();
    packet(100, 0, 0, 0);
    check_fire(100, 66019, 1, 0);
    setup(100);
    hold_after_data = 1;
    arm_comp = 65036;
    arm();
    packet(100, 0, 0, 0);
    if (state !== 5 || done_code !== 7 || fire_toggle || !done_toggle)
      $fatal(1, "one sample beyond release limit");
    setup(100);
    hold_after_data = 1;
    arm_comp = -501;
    arm();
    packet(100, 0, 0, 0);
    if (state !== 5 || done_code !== 7 || fire_toggle || !done_toggle)
      $fatal(1, "release at now must be silent");

    setup(64'hffffff00);
    arm_win_hi32 = 32'd4;
    arm();
    packet(64'hffffff00, 1, 0, 0);
    check_fire(32'hffffff00, 32'h000001f4, 0, 0);
    if (records != 1 || published != 64'hffffff00) $fatal(1, "wrapped timing");

    setup(64'hfffffffe);
    arm();
    packet(64'hfffffffe, 1, 0, 0);
    check_fire(32'hfffffffe, 32'h000002f2, 0, 0);
    if (records != 1 || published != 64'hfffffffe) $fatal(1, "tournament across sample zero");

    // A native window bisects the decimated phases across low-word wrap.
    // Only the sample at zero belongs to it. Preamble + frame + IFS is
    // 128 + 1536 + 2000 native samples and rounds up to three 1600-sample slots.
    ft1_1m_16 = 1;
    setup(64'hfffffffc);
    arm_win_lo32  = 32'hfffffffd;
    arm_win_hi32  = 32'd3;
    arm_mode_slot = 1;
    arm();
    packet(64'hfffffffc, 0, 0, 0);
    check_fire(0, 4672, 1, 0);
    if (records != 1 || published != 64'h100000000) $fatal(1, "1M A2 native window / slot");
    setup(400);
    arm();
    packet(400, 0, 4'b1111, 0);
    check_fire(400, 3936, 0, 0);
    if (records != 0 || failed != 1 || !rx_failure_crc || failure_sample != 1932)
      $fatal(1, "1M A2 CRC24 failure did not retain the native terminal tag");
    ft1_1m_16 = 0;

    setup(64'hfffffff8);
    tx_reply_take = 1;
    tick();
    tx_reply_take = 0;
    if (executor.reply_hi32 !== TAIL) $fatal(1, "wrapped mask horizon");
    s_sample = 64'h100000008;
    arm_win_lo32 = 0;
    arm_win_hi32 = 32;
    arm();
    packet(64'h100000008, 1, 0, 0);
    if (records != 0 || fire_toggle || state !== 1) $fatal(1, "inside tail");
    arm_cancel = 1;
    tick();
    arm_cancel = 0;
    s_sample   = AGE_BOUNDARY;
    tick();
    if (!executor.reply_seen) $fatal(1, "inclusive aging boundary");
    s_sample = s_sample + 1;
    tick();
    if (executor.reply_seen) $fatal(1, "reply mask did not age");
    arm_win_lo32 = AGE_BOUNDARY[31:0];
    arm_win_hi32 = AGE_BOUNDARY[31:0] + 48;
    arm();
    packet(AGE_BOUNDARY + 4, 1, 0, 0);
    check_fire(AGE_BOUNDARY[31:0] + 4, AGE_BOUNDARY[31:0] + 760, 0, 0);

    setup(100);
    arm();
    for (sample_index = 0; sample_index < 270; sample_index = sample_index + 1) begin
      s_valid = 1;
      s_sample = 100 + sample_index;
      s_bit = DATA_BITS[sample_index/4];
      tick();
    end
    s_discontinuity = 1;
    s_sample = 370;
    tick();
    s_discontinuity = 0;
    s_valid = 0;
    repeat (20) tick();
    check_fire(100, 984, 0, 0);
    if (truncated !== 15 || failed != 1 || rx_failure_crc || failure_sample != 370 || records != 0)
      $fatal(1, "multi-lane truncation");

    setup(100);
    // Seed just the sequence counter at its rollover boundary. All
    // allocations, lane seals, publication and retirement use the real path.
    executor.group_seq = 16'hffff;
    arm();
    packet(100, 0, 0, 0);
    if (published_seq !== 16'hffff || records != 1) $fatal(1, "pre-wrap retirement");
    arm_win_lo32 = 1000;
    arm_win_hi32 = 1008;
    arm();
    packet(1000, 1, 0, 0);
    if (published_seq !== 0 || records != 2 || published != 1000 || rx.publish_retired_group !== 0)
      $fatal(1, "wrapped group identity");

    setup(100);
    tx_other_take = 1;
    tick();
    tx_other_take = 0;
    s_sample = 100 + TAIL + 8 + 32'h10000000;
    tick();
    if (executor.other_seen !== 1) $fatal(1, "other mask boundary");
    s_sample = s_sample + 1;
    tick();
    if (executor.other_seen !== 0) $fatal(1, "other mask aging");

    // No physical bit stream asserts four header verdicts on one clock.
    // Inject only at the parser verdict seam to exercise the decoder's actual
    // beat aggregation, including disagreement and a lower-tagged second lane.
    setup(500);
    arm();
    s_sample = 760;
    force rx.ev_header_ok = 4'b1111;
    force rx.ev_body_ok = 4'b1111;
    force rx.lanes[0].lane.sync_sample = 64'd501;
    force rx.lanes[1].lane.sync_sample = 64'd498;
    force rx.lanes[2].lane.sync_sample = 64'd508;
    force rx.lanes[3].lane.sync_sample = 64'd540;
    force rx.lanes[0].lane.info = 20'h7e;
    force rx.lanes[1].lane.info = 20'h7e;
    force rx.lanes[2].lane.info = 20'h6e;
    force rx.lanes[3].lane.info = 20'h7e;
    tick();
    if (agg_hdr_lanes!==15 || agg_hdr_agree_lanes!==3 || agg_hdr_sync32!==501 ||
        agg_body_ok_lanes!==15 || agg_body_sync32!==501 || agg_body_info!==20'h7e)
      $fatal(1, "simultaneous beat aggregate");
    release rx.ev_header_ok;
    release rx.ev_body_ok;
    s_sample = 770;
    repeat (2) tick();
    if (transport_publish_valid !== 15 || transport_publish_allow[7:0] !== 8'hf3)
      $fatal(1, "simultaneous verdict");
    repeat (6) tick();
    check_fire(498, 1254, 0, 0);
    // At 4 Msym/s the FT2 parser seals an empty frame on the same
    // cycle as its header. The previous event has a different origin.
    setup(FT2_SYNC);
    ft2_test = 1;
    arm_mode_slot = 1;
    arm();
    s_sample = FT2_SYNC + 500;
    repeat (4) tick();
    force agg_hdr_valid = 1;
    force agg_hdr_lanes = 1;
    force agg_hdr_agree_lanes = 1;
    force agg_hdr_within24_lanes = 1;
    force agg_hdr_sync32 = FT2_SYNC;
    force agg_hdr_info = 20'h14;
    force agg_body_valid = 1;
    force agg_body_ok_lanes = 1;
    force agg_body_sync_low = FT2_SYNC & 63;
    tick();
    release agg_hdr_valid;
    release agg_hdr_lanes;
    release agg_hdr_agree_lanes;
    release agg_hdr_within24_lanes;
    release agg_hdr_sync32;
    release agg_hdr_info;
    release agg_body_valid;
    release agg_body_ok_lanes;
    release agg_body_sync_low;
    repeat (24) tick();
    // Sync minus the preamble, then two 125 us slots at 16 MS/s.
    check_fire(FT2_SYNC, FT2_SYNC - 160 + 4000, 0, 0);
    // Synthetic G frame with 245 symbols at 2M and 4:1 pilots.
    ft2_data_reply(1, 14, 224 * 8, 2, -128);
    ft2_data_reply(1, 14, 224 * 8, 2, 32);
    ft2_data_reply(0, 14, 224 * 16, 3, -208);
    // The 1M/16:1 G reference carried 13 bytes in 177 symbols.
    ft2_data_reply(0, 13, 166 * 16, 3, -208);
    $display(
        "PASS reply_exec data empty late-arm stagger simultaneous crc truncation owner slot wrap sequence mask aging deadline crc32 reservation");
    $finish;
  end
endmodule
