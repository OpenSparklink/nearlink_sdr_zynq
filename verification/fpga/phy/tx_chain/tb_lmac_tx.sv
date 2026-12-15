// SPDX-License-Identifier: AGPL-3.0-only
module tb_lmac_tx #(
    parameter FT2 = 0
);
  timeunit 1ns; timeprecision 1ps;
  reg clk = 0, dac_clk = 0, resetn = 0;
  always #(FT2 ? 6 : 5) clk = ~clk;
  always #(FT2 ? 15.625 : 62.5) dac_clk = ~dac_clk;
  reg dac_tick = 0;
  reg [31:0] now32 = 32'hffff_fc00;
  always @(posedge dac_clk) begin
    dac_tick <= ~dac_tick;
    if (dac_tick) now32 <= now32 + 1'b1;
  end

  reg enabled = 1, cancel = 0, load = 0, load_bank = 0, prepare = 0, fire = 0, reply = 0;
  reg permit = 1, retain_prepared = 1, connect = 1, lmac_mode = 1;
  reg [15:0] frame_tag, job_tag = 16'hf012;
  wire [15:0] epoch_tag = 16'hba21;
  wire [31:0] base32 = 32'h1234_5678, source_base32 = base32, absolute_now32 = base32 + now32;
  wire [15:0] source_epoch_tag = epoch_tag;
  wire [15:0] event_epoch_src = epoch_tag;
  wire [31:0] event_base_src = base32;
  reg [31:0] target32, origin32, event_end32, rx_lo32, rx_hi32;
  reg [10:0] length;
  reg [23:0] lid = 24'h654321;
  wire [6:0] seed = 7'h35;
  reg [19:0] info;
  reg crc32 = 0;
  wire peer_crc32 = 1, e_bit = 1, peer_nesn = 0, allow_self = 1, mode_slot = 1;
  reg [31:0] crc_init = 32'h123456;
  wire [15:0] ifs = 27, slot = 113, pre = 13;
  wire signed [31:0] comp = -7;
  reg byte_valid = 0;
  reg [7:0] byte_data = 8'hb9;
  reg launch_valid = 1, launch_bank = 0, launch_empty = 0, launch_flip = 0;
  reg [15:0] launch_frame;
  wire load_ready, byte_ready, loaded, prepare_ready, prepared, reject, quiet;
  wire result_valid, taken, unknown, tx_launch_idle, tx_transport_idle;
  wire [7:0] result_code;
  wire profile_ok = 1, now_valid = 1, absolute_valid = 1, epoch_valid = 1;
  reg tx_fence_src = 0, other_take = 0, reservation_enable = 1;
  wire [3:0] reply_token = 4'hb;
  wire current_bank = 0;
  wire [1:0] prepared_nesn = 2'b10;
  wire rx_groups_drained, dac_take, dac_last, dac_active, dac_expect_sample, frame_take_valid;
  wire signed [15:0] dac_i, dac_q;
  wire [16:0] dac_index;
  wire [15:0] frame_take_id;
  wire [31:0] first_take32, last_take32;
  wire exec_arm_load, exec_arm_cancel;
  wire [15:0] exec_arm_epoch, exec_arm_ifs, exec_arm_slot, exec_arm_pre;
  wire [31:0] exec_arm_win_lo32, exec_arm_win_hi32;
  wire signed [31:0] exec_arm_comp;
  wire exec_arm_mode_slot, exec_arm_crc32, exec_arm_e, exec_arm_peer_nesn, exec_arm_allow_self;
  wire exec_lmac_enable, exec_tx_reply_busy, exec_tx_reply_take, exec_tx_other_take, exec_dac_profile_ok;
  wire [3:0] exec_arm_token;
  wire [7:0] exec_arm_tag;
  reg exec_fire_toggle = 0, exec_fire_flip = 0, exec_fire_bank = 0, exec_done_toggle = 0;
  reg [31:0] exec_fire_time32;
  reg [7:0] exec_fire_tag, exec_done_tag;
  reg [3:0] exec_done_code = 0;
  reg exec_rx_groups_drained = 1;
  sle_phy_lmac_tx #(
      .FT2_ENABLE(FT2)
  ) dut (
      .ft2 (FT2 && connect),
      .ft2_factory(1'b0),
      .ft2_pilot4(1'b0),
      .rate(FT2 ? 2'd1 : 2'd0),
      .completed_long_reply(),
      .*
  );

  localparam [15:0] PAYLOAD_TAG = 16'hf821, EMPTY_TAG = 16'hc432;
  integer arms = 0, cancels = 0, count = 0, expected_count = 0;
  reg [ 7:0] observed_tag;
  reg [31:0] expected_target;
  reg [15:0] expected_tag;
  always @(posedge dac_clk)
    if (resetn) begin
      if ({exec_tx_reply_busy,exec_tx_reply_take,exec_tx_other_take,exec_dac_profile_ok} !==
            {dac_active,dac_take,other_take,profile_ok})
        $fatal(1, "executor feedback");
      if (exec_arm_cancel) cancels = cancels + 1;
      if (exec_arm_load) begin
        if (!exec_lmac_enable || {exec_arm_epoch,exec_arm_win_lo32,exec_arm_win_hi32,
                exec_arm_mode_slot,exec_arm_ifs,exec_arm_slot,exec_arm_pre,exec_arm_comp,
                exec_arm_crc32,exec_arm_e,exec_arm_peer_nesn,exec_arm_allow_self,exec_arm_token} !==
                {epoch_tag,rx_lo32,rx_hi32,mode_slot,ifs,slot,pre,comp,
                peer_crc32,e_bit,peer_nesn,allow_self,reply_token})
          $fatal(1, "ARM descriptor");
        observed_tag = exec_arm_tag;
        arms = arms + 1;
      end
      if (frame_take_valid !== (dac_take && count == 0 && expected_tag != 0))
        $fatal(1, "owner pulse");
      if (dac_take && dac_expect_sample !== 1'b1) $fatal(1, "unexpected DAC take");
      if (dac_take) begin
        if (!dac_active || !dac_tick || count>=expected_count || dac_index !== count[16:0] ||
                frame_take_id !== expected_tag || dac_last !== (count==expected_count-1) ||
                now32 !== expected_target+count || rx_groups_drained)
          $fatal(1, "DAC count=%d", count);
        count = count + 1;
      end
    end

  task prepare_bank(input bit bank);
    wait (load_ready);
    @(negedge clk);
    load_bank = bank;
    frame_tag = bank ? EMPTY_TAG : PAYLOAD_TAG;
    length = bank ? 0 : 1;
    crc32 = !FT2 && !bank;
    info = bank ? 20'h4 : 20'h200;
    load = 1;
    @(negedge clk);
    load = 0;
    if (!bank) begin
      wait (byte_ready);
      @(negedge clk);
      byte_valid = 1;
      @(negedge clk);
      byte_valid = 0;
    end
    wait (loaded && prepare_ready);
    @(negedge clk);
    prepare = 1;
    @(negedge clk);
    prepare = 0;
    wait (prepared);
  endtask

  task descriptor(input bit bank, input bit conditional_reply);
    @(negedge clk);
    reply = conditional_reply;
    launch_bank = bank;
    launch_frame = bank ? EMPTY_TAG : PAYLOAD_TAG;
    launch_empty = bank;
    launch_flip = bank;
    job_tag = job_tag + 1'b1;
    origin32 = now32;
    target32 = origin32 + 100;
    event_end32 = origin32 + (FT2 ? 1600 : 900);
    rx_lo32 = conditional_reply ? origin32 : target32 + (FT2 ? 1200 : 500);
    rx_hi32 = rx_lo32 + 30;
    expected_tag = bank ? 0 : PAYLOAD_TAG;
    expected_count = FT2 ? (bank ? 833 : 1105) : (bank ? 312 : 472);
    expected_target = target32;
    count = 0;
  endtask

  task launch;
    @(negedge clk);
    fire = 1;
    @(negedge clk);
    fire = 0;
  endtask

  task finish_tx;
    wait (result_valid);
    @(negedge clk);
    if (result_code !== 0 || !taken || unknown || !quiet || !tx_transport_idle ||
            count!=expected_count || first_take32 !== base32+expected_target ||
            last_take32 !== first_take32+expected_count-1)
      $fatal(1, "TX result %d count %d", result_code, count);
    expected_count = 0;
  endtask

  task exec_fire(input bit bank, input [7:0] tag);
    @(negedge dac_clk);
    exec_fire_bank = bank;
    exec_fire_flip = !bank;
    exec_fire_time32 = expected_target;
    exec_fire_tag = tag;
    exec_fire_toggle = ~exec_fire_toggle;
  endtask

  task exec_done(input [7:0] tag);
    @(negedge dac_clk);
    exec_done_code = 4'h6;
    exec_done_tag = tag;
    exec_done_toggle = ~exec_done_toggle;
  endtask

  task arm_reply(input bit bank);
    integer previous;
    previous = arms;
    descriptor(bank, 1);
    // The executor, rather than the direct-launch snapshot, selects this bank.
    launch_bank  = !bank;
    launch_valid = 0;
    launch;
    wait (arms == previous + 1);
  endtask

  initial begin
    #320 resetn = 1;
    wait (quiet);
    prepare_bank(0);
    prepare_bank(1);

    // TX_ONLY. Fence races a just-admitted launch across the two clocks.
    descriptor(0, 0);
    launch;
    @(negedge dac_clk);
    tx_fence_src = 1;
    #1;
    if (rx_groups_drained) $fatal(1, "fence prematurely acknowledged");
    fork
      begin
        wait (rx_groups_drained);
        if (count != (FT2 ? 1105 : 472) || !tx_transport_idle) $fatal(1, "fence skipped transport");
      end
      finish_tx();
    join
    launch;
    if (!result_valid || result_code !== 18 || taken) $fatal(1, "fenced admission");
    @(negedge dac_clk);
    tx_fence_src = 0;
    other_take   = 1;
    @(negedge dac_clk);
    other_take = 0;
    repeat (3) @(negedge clk);

    // TX_FIRST_RX uses the same direct launch, with a following RX window.
    descriptor(1, 0);
    launch;
    finish_tx;
    if (arms != 0 || (last_take32 - base32 - target32) >= (rx_lo32 - target32))
      $fatal(1, "TX before RX");

    // RX_THEN_REPLY: stale returns must not launch or retire this arm.
    arm_reply(0);
    exec_done(observed_tag - 1'b1);
    exec_fire(1, observed_tag - 1'b1);
    repeat (6) @(negedge clk);
    if (result_valid || !tx_transport_idle) $fatal(1, "stale return");
    exec_fire(0, observed_tag);
    finish_tx;
    arm_reply(1);
    exec_fire(1, observed_tag);
    finish_tx;

    arm_reply(0);
    exec_done(observed_tag);
    wait (result_valid);
    if (taken || result_code !== 38 || count) $fatal(1, "executor terminal");

    arm_reply(0);
    @(negedge clk);
    cancel = 1;
    @(negedge clk);
    cancel = 0;
    wait (cancels == 1 && quiet);
    if (prepared || count || taken) $fatal(1, "cancel left candidate");
    prepare_bank(0);
    launch_valid = 1;
    descriptor(0, 0);
    // Enough room for the target, but one sample short of the complete frame.
    event_end32 = target32 + expected_count - 1;
    launch;
    wait (result_valid);
    if (result_code !== 9 || taken || count) $fatal(1, "frame window bound");
    descriptor(0, 0);
    retain_prepared = 0;
    launch;
    finish_tx;
    if (prepared) $fatal(1, "single-use candidate retained");
    @(negedge dac_clk);
    exec_rx_groups_drained = 0;
    #1;
    if (rx_groups_drained) $fatal(1, "executor still owns RX group");
    @(negedge dac_clk);
    exec_rx_groups_drained = 1;
    wait (rx_groups_drained);

    // Non-LMAC A1 TX_ONLY path (connect=0, lmac_mode=0, retains disabled).
    @(negedge clk);
    connect = 0;
    lmac_mode = 0;
    retain_prepared = 0;
    lid = 24'hffffff;
    crc_init = 32'h00555555;
    load_bank = 0;
    frame_tag = 16'h0101;
    length = 16;
    crc32 = 0;
    info = {8'd16, 12'd0};
    load = 1;
    @(negedge clk);
    load = 0;
    repeat (16) begin
      wait (byte_ready);
      @(negedge clk);
      byte_valid = 1;
      @(negedge clk);
      byte_valid = 0;
    end
    wait (loaded && prepare_ready);
    @(negedge clk);
    prepare = 1;
    @(negedge clk);
    prepare = 0;
    wait (prepared);
    @(negedge clk);
    reply = 0;
    launch_valid = 0;
    launch_bank = 0;
    job_tag = job_tag + 1'b1;
    origin32 = now32;
    target32 = origin32 + 100;
    event_end32 = origin32 + 1500;
    expected_tag = 0;
    expected_count = 16 * 32 + 408;
    expected_target = target32;
    count = 0;
    launch;
    finish_tx;
    if (frame_take_valid || prepared) $fatal(1, "A1 unexpected owner or retain");

    $display(
        "PASS lmac_tx two_banks TX_ONLY TX_FIRST_RX RX_THEN_REPLY A1 payload empty tags stamps fence cancel recovery");
    $finish;
  end
  initial #2500000 $fatal(1, "timeout state=%d count=%d arms=%d", dut.launch_state, count, arms);
endmodule
