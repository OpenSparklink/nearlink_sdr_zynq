// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
// Real production queue, its one owner, shared AES8 and SECURITY CDC binding.
// The input fixture is a complete CRC-qualified frame (the queue contract).
module tb_sec_rx_queue #(
    parameter RESIDENT_CACHE = 0,
    parameter FAST_AES = 0,
    parameter RESET_RELEASE = 0,
    parameter realtime SOURCE_HALF = 8,
    CPU_HALF = 5
);
  reg clk = 0, cpu_clk = 0, rst = 1, run_source = 1;
  always #(SOURCE_HALF) if (run_source) clk = ~clk;
  always #(CPU_HALF) cpu_clk = ~cpu_clk;
  reg context_valid = 0, clear = 0;
  reg  [720:0] security_cpu = 0;
  wire [720:0] security;
  wire enabled, owner_reset, install, destroy, binding_ready, binding_hold;
  wire initial_sn, initial_nesn;
  wire [63:0] connection;
  wire current_valid, lookahead_valid;
  wire [175:0] live_link;
  wire owner_ready, owner_quiet;
  wire [79:0] owner_counters;
  reg freeze = 0;
  sle_io_rx_owner #(
      .SECURITY(1)
  ) binding (
      .cpu_clk(cpu_clk),
      .cpu_resetn(!rst),
      .context_valid_cpu(context_valid),
      .clear_cpu(clear),
      .connection_cpu(64'd13),
      .epoch_cpu(security_cpu[687:624]),
      .initial_sn_cpu(1'b0),
      .initial_nesn_cpu(1'b0),
      .retain_start_cpu(1'b0),
      .plain_seed_cpu(78'd0),
      .security_cpu(security_cpu),
      .hold_cpu(binding_hold),
      .ready_cpu(binding_ready),
      .source_clk(clk),
      .source_resetn(!rst),
      .source_quiet(owner_quiet),
      .source_closed(1'b1),
      .source_ready(owner_ready),
      .source_counters(owner_counters),
      .source_tx_pending(current_valid || lookahead_valid),
      .source_frozen(freeze),
      .enable_src(enabled),
      .reset_src(owner_reset),
      .install_src(install),
      .connection_src(connection),
      .initial_sn_src(initial_sn),
      .initial_nesn_src(initial_nesn),
      .security_src(security),
      .destroy_src(destroy)
  );
  reg s_valid = 0;
  wire s_consume;
  reg [10:0] s_length;
  reg [19:0] s_info;
  wire [10:0] s_addr;
  reg [7:0] s_data;
  wire frame_valid;
  wire [10:0] frame_length;
  wire [7:0] data;
  reg [10:0] read_index = 0;
  reg reserve = 0;
  reg [1:0] reserve_mask = 1;
  reg [31:0] window_open = 0;
  reg [3:0] token = 1, observation_token = 0;
  wire reserve_ready, reserve_done;
  wire [3:0] credit_token;
  wire [1:0] credit_mask, observations, held;
  wire [127:0] observation0;
  wire groups_drained;
  reg [1:0] retire = 0;
  reg slot_request = 0, copy_done = 0;
  reg [2:0] slot_op = 0;
  wire slot_ready, slot_done;
  wire [ 1:0] slot_code;
  wire [31:0] generation0;
  reg prepare = 0, take = 0;
  reg [63:0] prepared_id = 1, taken_id = 1;
  wire prepare_accept, take_accept;
  wire [63:0] current_id, lookahead_id;
  wire expected_nesn;
  reg tx_job = 0, tx_byte = 0, tx_last = 0, tx_ack = 0, tx_read = 0, tx_read_accept = 0;
  reg [63:0] tx_id = 1;
  reg [10:0] tx_length, tx_read_index = 0;
  reg [7:0] tx_data = 0;
  wire tx_ready, tx_reject, tx_byte_ready, tx_failed, tx_read_ready, tx_read_valid;
  wire [7:0] tx_read_data;
  localparam [95:0] SECREF = {32'h12345678, 64'h4000000000000010};
  reg tx_result = 0;
  reg [31:0] tx_generation = 1;
  wire bridge_done;
  wire hw_job, hw_ready, hw_reject, hw_cached, hw_cache_slot, hw_byte, hw_last, hw_byte_ready;
  wire hw_result,hw_failed,hw_ack,hw_read,hw_read_ready,hw_read_valid,hw_read_accept,hw_settled;
  wire [63:0] hw_id;
  wire [95:0] hw_ref;
  wire [10:0] hw_length, hw_read_index;
  wire [7:0] hw_data, hw_read_data;
  wire current_sn, lookahead_sn;
  always @(posedge cpu_clk) begin
    if (rst || tx_ack) tx_result <= 0;
    else if (bridge_done) tx_result <= 1;
  end
  assign tx_reject = 0;
  sle_io_sec_tx bridge (
      .cpu_clk(cpu_clk),
      .cpu_resetn(!rst),
      .clear_cpu(clear),
      .request_cpu(tx_job),
      .frame_cpu(tx_id),
      .generation_cpu(tx_generation),
      .switch_src(1'b0),
      .restored_meta(66'd0),
      .security_cpu(SECREF),
      .length_cpu(tx_length),
      .ready_cpu(tx_ready),
      .idle_cpu(),
      .done_cpu(bridge_done),
      .failed_cpu(tx_failed),
      .sn_cpu(),
      .nesn_cpu(),
      .byte_valid_cpu(tx_byte),
      .byte_last_cpu(tx_last),
      .byte_cpu(tx_data),
      .byte_ready_cpu(tx_byte_ready),
      .read_cpu(tx_read),
      .read_index_cpu(tx_read_index),
      .read_ready_cpu(tx_read_ready),
      .read_valid_cpu(tx_read_valid),
      .read_data_cpu(tx_read_data),
      .read_accept_cpu(tx_read_accept),
      .source_clk(clk),
      .source_resetn(!rst),
      .enable_src(enabled),
      .reset_src(owner_reset),
      .destroy_src(destroy),
      .quiesce_src(freeze),
      .expected_security_src(security[559:464]),
      .current_valid_src(current_valid),
      .current_sn_src(current_sn),
      .lookahead_valid_src(lookahead_valid),
      .lookahead_sn_src(lookahead_sn),
      .expected_nesn_src(expected_nesn),
      .current_id_src(current_id),
      .lookahead_id_src(lookahead_id),
      .job_src(hw_job),
      .frame_src(hw_id),
      .security_src(hw_ref),
      .length_src(hw_length),
      .job_ready_src(hw_ready),
      .job_reject_src(hw_reject),
      .cached_src(hw_cached),
      .cache_slot_src(hw_cache_slot),
      .byte_valid_src(hw_byte),
      .byte_last_src(hw_last),
      .byte_src(hw_data),
      .byte_ready_src(hw_byte_ready),
      .result_src(hw_result),
      .result_failed_src(hw_failed),
      .result_ack_src(hw_ack),
      .read_src(hw_read),
      .read_index_src(hw_read_index),
      .read_ready_src(hw_read_ready),
      .read_valid_src(hw_read_valid),
      .read_data_src(hw_read_data),
      .read_accept_src(hw_read_accept),
      .access_settled_src(hw_settled)
  );
  reg erase_write = 0;
  reg [11:0] erase_address = 0;
  sle_phy_rx_frame_queue #(
      .RESIDENT_CACHE(RESIDENT_CACHE),
      .CONTEXT_COUNT(RESIDENT_CACHE ? 8 : 1),
      .BRAM_CONTEXT(RESIDENT_CACHE),
      .RETAIN_SLOTS(1),
      .RX_RESERVATIONS(1),
      .RX_LMAC(1),
      .TX_LMAC(1),
      .SECURITY(1),
      .FAST_AES(FAST_AES),
      .LOCAL_RESET_RELEASE(RESET_RELEASE)
  ) dut (
      .erase_write(erase_write),
      .erase_address(erase_address),
      .candidate_meta(104'd0),
      .context_switch_valid(1'b0),
      .context_switch_idle(1'b0),
      .context_switch_slot(3'd0),
      .fast_clk(cpu_clk),
      .clk(clk),
      .rst(rst),
      .cancel(1'b0),
      .groups_drained(groups_drained),
      .s_valid(s_valid),
      .s_consume(s_consume),
      .s_connect(1'b1),
      .s_crc32(1'b0),
      .s_length(s_length),
      .s_info(s_info),
      .s_sample(64'd10),
      .s_segment(64'd1),
      .s_phase(2'd0),
      .s_rd_addr(s_addr),
      .s_rd_data(s_data),
      .frame_valid(frame_valid),
      .frame_ready(1'b0),
      .frame_connect(),
      .frame_crc32(),
      .frame_length(frame_length),
      .frame_info(),
      .frame_sample(),
      .frame_segment(),
      .frame_phase(),
      .rd_addr(read_index),
      .rd_data(data),
      .slot_request(slot_request),
      .slot_op(slot_op),
      .slot_index(1'b0),
      .slot_generation(generation0),
      .slot_ready(slot_ready),
      .slot_done(slot_done),
      .slot_code(slot_code),
      .copy_done(copy_done),
      .held(held),
      .exhausted(),
      .release_requested(),
      .all_results_acked(),
      .copy_in_progress(),
      .producer_drained(),
      .generation0(generation0),
      .generation1(),
      .published(),
      .published_slot(),
      .oldest_slot(),
      .reserve_request(reserve),
      .reserve_token(token),
      .reserve_mask(reserve_mask),
      .reserve_ready(reserve_ready),
      .reserve_done(reserve_done),
      .credit_token(credit_token),
      .credit_mask(credit_mask),
      .reservation_ok(),
      .observation_retire(retire),
      .observation_token(observation_token),
      .observation_window_open(window_open),
      .observation_window_close(32'd100000),
      .observation_self(),
      .s_last_low(24'd100),
      .failure_valid(1'b0),
      .failure_crc(1'b0),
      .failure_anchor(64'd0),
      .failure_terminal_low(24'd0),
      .failure_info(20'd0),
      .capacity_drops(),
      .observation_valid(observations),
      .observation_length0(),
      .observation_length1(),
      .observation0(observation0),
      .observation1(),
      .freeze(freeze),
      .freeze_keep_window(1'b0),
      .lmac_enable(enabled),
      .lmac_reset(owner_reset),
      .lmac_install(install),
      .lmac_initial_sn(initial_sn),
      .lmac_initial_nesn(initial_nesn),
      .lmac_allow(!freeze),
      .lmac_connection(connection),
      .lmac_ready(owner_ready),
      .lmac_quiet(owner_quiet),
      .lmac_state(live_link),
      .lmac_counters(owner_counters),
      .lmac_bidirectional(1'b1),
      .lmac_reserve(1'b0),
      .lmac_seal(1'b0),
      .lmac_prepare(prepare),
      .lmac_take(take),
      .lmac_frame_id(prepared_id),
      .lmac_take_id(taken_id),
      .lmac_seal_counter(39'd0),
      .lmac_reserve_accept(),
      .lmac_reserve_reject(),
      .lmac_reserve_sn(),
      .lmac_reserve_counter(),
      .lmac_seal_accept(),
      .lmac_seal_reject(),
      .lmac_prepare_accept(prepare_accept),
      .lmac_prepare_reject(),
      .lmac_take_accept(take_accept),
      .lmac_take_reject(),
      .lmac_current_valid(current_valid),
      .lmac_current_sn(current_sn),
      .lmac_lookahead_valid(lookahead_valid),
      .lmac_lookahead_sn(lookahead_sn),
      .lmac_expected_nesn(expected_nesn),
      .lmac_current_id(current_id),
      .lmac_lookahead_id(lookahead_id),
      .lmac_reply_commit(),
      .lmac_reply_valid(),
      .lmac_reply_nesn(),
      .lmac_reply_id(),
      .lmac_ack_valid(),
      .lmac_acked_id(),
      .security(security),
      .security_live(enabled && security[720]),
      .security_destroy(destroy),
      .sec_tx_job(hw_job),
      .sec_tx_job_ready(hw_ready),
      .sec_tx_job_reject(hw_reject),
      .sec_tx_cached(hw_cached),
      .sec_tx_cache_slot(hw_cache_slot),
      .sec_tx_id(hw_id),
      .sec_tx_ref(hw_ref),
      .sec_tx_length(hw_length),
      .sec_tx_byte_valid(hw_byte),
      .sec_tx_byte_last(hw_last),
      .sec_tx_byte_data(hw_data),
      .sec_tx_byte_ready(hw_byte_ready),
      .sec_tx_result_valid(hw_result),
      .sec_tx_result_failed(hw_failed),
      .sec_tx_result_ack(hw_ack),
      .sec_tx_read(hw_read),
      .sec_tx_read_index(hw_read_index),
      .sec_tx_read_ready(hw_read_ready),
      .sec_tx_read_valid(hw_read_valid),
      .sec_tx_read_data(hw_read_data),
      .sec_tx_read_accept(hw_read_accept),
      .sec_tx_access_settled(hw_settled),
      .diagnostic_hold(1'b0),
      .diagnostic_state()
  );
  integer n, i, t, checks = 0, cases = 0, cycle = 0, corrupt = 0;
  realtime accepted_at;
  always @(posedge clk) begin
    if (dut.lmac_accept) accepted_at = $realtime;
    if (dut.lmac_commit && FAST_AES)
      $display(
          "CCM_BUDGET length=%0d source_period_ns=%0f cpu_period_ns=%0f accept_to_commit_us=%0f",
          n,
          2 * SOURCE_HALF,
          2 * CPU_HALF,
          ($realtime - accepted_at) / 1000.0
      );
  end
  reg [7:0] rx[0:534], tx[0:534];
  reg duplicate = 0, plaintext_fixture = 0, altered_plain = 0;
  reg [ 38:0] counter;
  reg [720:0] original;
  string rx_path, tx_path;
  always @(posedge clk)
    if (s_valid)
      s_data <= (plaintext_fixture ? (s_addr == 0 ? 8'd6 : (altered_plain && s_addr == 1 ? 8'd1 : 8'd0)) :
                      (s_addr < n ? rx[33+n+s_addr] : rx[29+s_addr-n])) ^
            ((corrupt != 0 && s_addr == n+3) ? 8'h01 : 8'h00);
  task tick;
    @(posedge clk) #1;
    cycle++;
  endtask
  task ck(input bit good, input string msg);
    checks++;
    if (!good) $fatal(1, "SEC queue n=%0d case=%0d cycle=%0d: %s", n, cases, cycle, msg);
  endtask
  task tx_request;
    @(negedge cpu_clk);
    ck(tx_ready, "CPU request accepted only at ready");
    tx_job = 1;
    @(negedge cpu_clk);
    tx_job = 0;
  endtask
  task tx_acknowledge;
    @(negedge cpu_clk);
    tx_ack = 1;
    @(negedge cpu_clk);
    tx_ack = 0;
  endtask
  task init;
    rst = 1;
    context_valid = 0;
    freeze = 0;
    clear = 0;
    s_valid = 0;
    retire = 0;
    slot_request = 0;
    tx_job = 0;
    tx_byte = 0;
    tx_ack = 0;
    tx_read = 0;
    prepare = 0;
    take = 0;
    tick();
    tick();
    rst = 0;
    repeat (4200) tick();
    ck(owner_quiet, "startup actual RAM scrub completes before install");
    security_cpu = original;
    context_valid = 1;
    t = 0;
    while (!binding_ready && t < 2000) begin
      tick();
      t++;
    end
    // The plaintext install passes only plain_seed_cpu (zero here). The
    // complete immutable bundle crosses only on the subsequent secure upgrade.
    ck(binding_ready && security === (original[720] ? original : 721'd0),
       "installed bundle matches plaintext seed or full secure context");
    ck(dut.owner_next_rx == {1'b0, counter} && dut.owner_next_tx == {1'b0, counter},
       "both real owners install counters");
    if (original[720]) begin
      security_cpu = ~original;
      repeat (5) tick();
      ck(security === original, "external mutation cannot alter installed bundle");
    end
  endtask
  task slot(input [2:0] op);
    while (!slot_ready) tick();
    slot_op = op;
    slot_request = 1;
    tick();
    slot_request = 0;
    while (!slot_done) tick();
    ck(slot_code == 0, "real slot operation accepts exact generation");
    tick();
  endtask
  task open_window;
    while (!reserve_ready) tick();
    reserve = 1;
    tick();
    reserve = 0;
    ck(reserve_done, "source queue reserves actual result/delivery");
    observation_token = credit_token;
    repeat (3) tick();
  endtask
  task receive(input bit bad, input bit repeat_sn);
    cases++;
    corrupt   = bad;
    duplicate = repeat_sn;
    open_window();
    s_info = ((n + 4) << 9) | 3;  // same SN=0 and protocol id for exact duplicate
    s_valid = 1;
    t = 0;
    while (!s_consume && t < 20000) begin
      if (!dut.lmac_commit) ck(!held[0], "no publication before authenticated owner commit");
      tick();
      t++;
    end
    ck(s_consume, $sformatf(
       "RX settles queue=%d auth_action=%h owner_result=%b core=%d",
       dut.state,
       dut.retained.lmac.secure.crypto.rx.action,
       dut.lmac_result_valid,
       dut.retained.lmac.secure.crypto.cipher.core.state
       ));
    s_valid = 0;
    t = 0;
    while (!groups_drained && t < 12000) begin
      tick();
      t++;
    end
    ck(groups_drained && observations[0], "cipher scrub and queue drain precede result retirement");
    if (bad) begin
      ck(!frame_valid && dut.owner_next_rx == {1'b0, counter} && observation0[123:116] == 13,
         "bad MIC never publishes or advances");
    end else if (repeat_sn) begin
      ck(!frame_valid && dut.owner_next_rx == {1'b0, counter} + 1 && expected_nesn,
         "exact duplicate commits no second delivery/counter");
    end else begin
      ck(
          frame_valid&&frame_length==n&&dut.owner_next_rx=={1'b0,counter}+1&&expected_nesn,
          "authenticated plaintext publication and counter");
      slot(0);
      for (i = 0; i < n; i++) begin
        read_index = i;
        tick();
        ck(data === rx[33+i], "private plaintext byte matches independent oracle");
      end
      copy_done = 1;
      tick();
      copy_done = 0;
      slot(1);
      slot(2);
      slot(3);
      while (held[0] || !groups_drained) tick();
    end
    retire = 1;
    tick();
    retire = 0;
    repeat (5) tick();
    token = token + 1;
  endtask
  task teardown;
    @(negedge cpu_clk);
    clear = 1;
    @(negedge cpu_clk);
    clear = 0;
    t = 0;
    while (binding_hold && t < 16000) begin
      tick();
      t++;
    end
    ck(!binding_hold && security === 0 && binding.secret_cpu === 0,
       "clear ACK follows source and CPU key erasure");
    for (i = 0; i < 4096; i++) ck(dut.payload_store.payload_ram[i] === 0, "physical queue plaintext erasure");
    context_valid = 0;
    tick();
  endtask
  // Start a dormant slot wipe before sending CLEAR through the real mailbox.
  // Nonzero sentinels make a skipped address visible even in an unused slot.
  task overlap_erase;
    integer offset, scanned, collisions;
    reg [ 7:0] slots;
    reg [11:0] expected;
    for (offset = 0; offset < 4096; offset++) dut.retained.lmac.owner.rx.wire_ram[offset] = 8'hff;
    scanned = 0;
    collisions = 0;
    slots = 0;
    erase_write = 1;
    erase_address = {3'd5, 9'd0};
    fork
      begin
        repeat (96) tick();
        teardown();
      end
      begin
        while (scanned < 4096) begin
          @(posedge clk);
          ck(binding_hold && !dut.security_cleared, "no early CLEAR completion");
          if (erase_write || (dut.payload_store.scrub_active && dut.payload_store.scrub_all)) begin
            expected = erase_write ? erase_address : scanned;
            ck(
                dut.retained.lmac.owner.rx.erase_byte &&
               dut.retained.lmac.owner.rx.history_address === expected,
                "history write has the granted address");
            ck(
                dut.retained.lmac.owner.erase_valid === (expected[8:0] == 0) &&
               dut.retained.lmac.owner.erase_slot === expected[11:9],
                "slot clear matches granted history address");
            if (!erase_write) begin
              if (expected[8:0] == 0) slots[expected[11:9]] = 1;
              scanned++;
            end else if (dut.payload_store.scrub_active && dut.payload_store.scrub_all) collisions++;
          end
          #1;
          if (erase_write) begin
            erase_write = !(&erase_address[8:0]);
            erase_address++;
          end
        end
        ck(collisions > 0 && slots == 8'hff && dut.security_cleared,
           "overlap exercised and every slot cleared before ACK");
        for (offset = 0; offset < 4096; offset++)
        ck(dut.retained.lmac.owner.rx.wire_ram[offset] === 0, "physical RX history erased");
        $display("PASS history_overlap contested=%0d bytes=%0d slots=%h", collisions, scanned,
                 slots);
      end
    join
  endtask
  task activation_receive(input bit plain, input bit dup, input bit rejected = 0);
    plaintext_fixture = plain;
    s_length = plain ? 3 : n + 4;
    open_window();
    s_info = (s_length << 9) | (plain ? 0 : 8);
    s_valid = 1;
    t = 0;
    while (!s_consume && t < 10000) begin
      tick();
      t++;
    end
    ck(s_consume, "activation frame consumed by real queue");
    s_valid = 0;
    t = 0;
    while (!groups_drained && t < 10000) begin
      tick();
      t++;
    end
    ck(groups_drained && observations[0], "activation terminal/cipher drain");
    if (rejected) begin
      ck(!live_link[8] && !frame_valid && held == 0,
         "invalid boundary plaintext has no committed link or delivery");
    end else begin
      ck(live_link[8] && live_link[3] == dup && live_link[2] == !dup,
         "activation new/duplicate owner verdict");
      ck(live_link[10] == (plain && security[720]), "only retained plain retry has exception fact");
      if (!dup) begin
        ck(frame_valid && frame_length == 3, "activation plaintext delivered once");
        slot(0);
        for (integer k = 0; k < 3; k++) begin
          read_index = k;
          tick();
          ck(data == (k == 0 ? (plain ? 6 : 7) : 0), "activation exact control bytes");
        end
        copy_done = 1;
        tick();
        copy_done = 0;
        slot(1);
        slot(2);
        slot(3);
        while (held[0] || !groups_drained) tick();
      end else ck(!frame_valid, "boundary retry cannot redeliver");
    end
    retire = 1;
    tick();
    retire = 0;
    repeat (6) tick();
    token++;
  endtask
  task activate_checks;
    reg [720:0] secure_bundle;
    reg [ 63:0] old_seq;
    secure_bundle = original;
    secure_bundle[422:384] = 1;
    secure_bundle[461:423] = 0;
    original[720] = 0;
    original[461:384] = 0;
    counter = 0;
    init();
    activation_receive(1, 0);
    ck(dut.owner_next_rx == 1 && dut.owner_next_tx == 0 && expected_nesn,
       "plaintext unique frame advances existing owner");
    old_seq = dut.retained.lmac.owner.link_state_seq;
    @(negedge cpu_clk);
    security_cpu = secure_bundle;
    if ($test$plusargs("ACTIVATE_BAD_COUNTER")) security_cpu[422:384] = 0;
    repeat (10) @(negedge cpu_clk);
    t = 0;
    while (binding.cpu_state != 2 && t < 1000) begin
      tick();
      t++;
    end
    if ($test$plusargs("ACTIVATE_BAD_COUNTER")) begin
      ck(!binding_ready && !security[720] && dut.owner_next_rx == 1 && expected_nesn,
         "mismatched activation counter rejected without resetting link");
      teardown();
      $display("PASS secure_activation bad_counter preserves_link teardown");
      $finish;
    end
    ck(
        binding_ready && security==secure_bundle && !owner_reset &&
           dut.owner_next_rx==1 && dut.owner_next_tx==0 && expected_nesn &&
           dut.retained.lmac.owner.link_state_seq==old_seq,
        "secure activation preserves SN/NESN counters and link sequence");
    if ($test$plusargs("ACTIVATE_ALTERED")) begin
      altered_plain = 1;
      activation_receive(1, 1, 1);
      ck(dut.owner_next_rx == 1 && expected_nesn, "altered 0006 cannot advance owner");
      teardown();
      $display("PASS secure_activation altered0006 rejected teardown");
      $finish;
    end
    activation_receive(1, 1);
    ck(dut.owner_next_rx == 1 && expected_nesn, "0006 retry preserves cipher cursor");
    activation_receive(0, 0);
    ck(dut.owner_next_rx == 2 && !expected_nesn, "authenticated 0007 advances inherited counter");
    if ($test$plusargs("ACTIVATE_EXPIRED")) begin
      activation_receive(1, 0, 1);
      ck(dut.owner_next_rx == 2 && !expected_nesn, "secure commit expires plain exception");
      teardown();
      $display("PASS secure_activation expired0006 rejected teardown");
      $finish;
    end
    activation_receive(0, 1);
    ck(dut.owner_next_rx == 2 && !expected_nesn, "secure retry preserves inherited counter");
    teardown();
    $display(
        "PASS secure_activation plain0006 preserved_owner plain_retry secure0007 secure_retry teardown");
    $finish;
  endtask
  initial begin
    if (!$value$plusargs(
            "length=%d", n
        ) || !$value$plusargs(
            "vector=%s", rx_path
        ) || !$value$plusargs(
            "tx_vector=%s", tx_path
        ))
      $fatal(1, "missing vectors");
    $readmemh(rx_path, rx, 0, 32 + 2 * n);
    $readmemh(tx_path, tx, 0, 32 + 2 * n);
    counter  = {rx[20][6:0], rx[19], rx[18], rx[17], rx[16]};
    original = 0;
    for (i = 0; i < 16; i++) begin
      original[127-8*i-:8] = rx[i];
      original[255-8*i-:8] = tx[i];
    end
    for (i = 0; i < 8; i++) begin
      original[319-8*i-:8] = rx[21+i];
      original[383-8*i-:8] = tx[21+i];
    end
    original[422:384] = counter;
    original[461:423] = counter;
    original[462] = 1;
    original[463] = 0;
    original[559:464] = SECREF;
    original[623:560] = 11;
    original[687:624] = 12;
    original[719:688] = 14;
    original[720] = 1;
    s_length = n + 4;
    tx_length = n;
    if ($test$plusargs("ACTIVATE")) activate_checks();
    init();
    cases++;
    tx_request();
    for (i = 0; i < n; i++) begin
      @(negedge cpu_clk);
      while (!tx_byte_ready) @(negedge cpu_clk);
      tx_data = tx[33+i];
      tx_last = i == n - 1;
      tx_byte = 1;
      @(negedge cpu_clk);
      tx_byte = 0;
    end
    while (!tx_result) tick();
    ck(!tx_failed && dut.owner_next_tx == {1'b0, counter} + 1, "TX seals through production owner");
    tx_acknowledge();
    for (i = 0; i < n + 4; i++) begin
      @(negedge cpu_clk);
      while (!tx_read_ready) @(negedge cpu_clk);
      tx_read_index = i;
      tx_read = 1;
      @(negedge cpu_clk);
      tx_read = 0;
      while (!tx_read_valid) @(negedge cpu_clk);
      ck(tx_read_data === (i < n ? tx[33+n+i] : tx[29+i-n]), "actual cached cipher and MIC");
      tx_read_accept = 1;
      @(negedge cpu_clk);
      tx_read_accept = 0;
    end
    tx_request();
    while (!tx_result) tick();
    ck(!tx_failed && dut.owner_next_tx == {1'b0, counter} + 1,
       "same full FRAME generation reuses ciphertext without new nonce");
    tx_acknowledge();
    tx_generation = 2;
    tx_request();
    while (!tx_result) tick();
    ck(tx_failed && dut.owner_next_tx == {1'b0, counter} + 1,
       "cached FRAME wrong generation rejected before cipher");
    tx_acknowledge();
    tx_generation = 1;
    receive(0, 0);
    receive(0, 1);
    if (RESIDENT_CACHE) overlap_erase();
    else teardown();
    init();
    // Complete CRC-qualified non-peer input cannot bypass the secure
    // owner into a public plaintext slot, even with SELF credit.
    cases++;
    reserve_mask = 2;
    window_open  = 20;
    open_window();
    corrupt = 0;
    s_info = ((n + 4) << 9) | 3;
    s_valid = 1;
    t = 0;
    while (!s_consume && t < 100) begin
      tick();
      t++;
    end
    ck(s_consume && !frame_valid && held == 0 && dut.owner_next_rx == {1'b0, counter},
       "unowned secure input discarded before publication/counter mutation");
    s_valid = 0;
    retire  = 2;
    tick();
    retire = 0;
    repeat (5) tick();
    reserve_mask = 1;
    window_open = 0;
    token = token + 1;
    receive(1, 0);
    teardown();
    $display("PASS sec_rx_queue length=%0d cases=%0d checks=%0d cycles=%0d", n, cases, checks,
             cycle);
    $finish;
  end
  initial begin
    #50000000;
    $fatal(1, "SEC queue integration deadline");
  end
endmodule

module tb_rx_auth_model;
  reg clk = 0, reset = 1;
  always #5 clk = ~clk;
  reg request, granted, load_ready, start_ready, last_wire, finish_ready;
  reg result_valid, auth_ready, auth_ok, last_plain, owner_done, quiet, abort;
  wire [15:0] action;
  rx_auth_sle_rx_auth_control dut (
      .clk_enable(1'b1),
      .ce_out(),
      .*
  );
  string path;
  integer fd, count = 0, fields, wanted, a[0:12], k;
  initial begin
    if (!$value$plusargs("VECTORS=%s", path)) $fatal(1, "missing model vectors");
    fd = $fopen(path, "r");
    if (!fd) $fatal(1, "cannot read model vectors");
    {request,granted,load_ready,start_ready,last_wire,finish_ready,result_valid,auth_ready,auth_ok,last_plain,owner_done,quiet,abort} = 0;
    repeat (2) @(negedge clk);
    reset = 0;
    while (!$feof(
        fd
    )) begin
      for (k = 0; k < 13; k++) begin
        fields = $fscanf(fd, "%d", a[k]);
        if (fields != 1) $fatal(1, "malformed model input");
      end
      fields = $fscanf(fd, "%d\n", wanted);
      if (fields != 1) $fatal(1, "malformed model output");
      request = a[0];
      granted = a[1];
      load_ready = a[2];
      start_ready = a[3];
      last_wire = a[4];
      finish_ready = a[5];
      result_valid = a[6];
      auth_ready = a[7];
      auth_ok = a[8];
      last_plain = a[9];
      owner_done = a[10];
      quiet = a[11];
      abort = a[12];
      #1;
      if (action !== wanted[15:0])
        $fatal(1, "model/HDL mismatch cycle=%0d actual=%h expected=%h", count, action, wanted);
      count++;
      @(negedge clk);
    end
    $fclose(fd);
    if (count != 27) $fatal(1, "missing model cases");
    $display("PASS rx_auth_model cycles=%0d", count);
    $finish;
  end
endmodule

// Actual pinned AES core, unrelated clocks, held mailbox and stopped-clock erase.
module tb_aes8_cdc #(
    parameter RESET_RELEASE = 0
);
  reg run_source = 1;
  reg clk = 0, fast_clk = 0, run_fast = 1, rst = 1, reset_n = 0, next = 0;
  always #62.5 if (run_source) clk = ~clk;
  always #6 if (run_fast) fast_clk = ~fast_clk;
  reg [127:0] key = 128'h000102030405060708090a0b0c0d0e0f;
  reg [127:0] block = 128'h00112233445566778899aabbccddeeff;
  wire ready, result_valid, cleared;
  wire [127:0] result;
  wire clear_token = !reset_n;
  wire keep_output = 1'b0;
  sle_sec_aes8_cdc #(
      .LOCAL_RESET_RELEASE(RESET_RELEASE)
  ) dut (
      .scrub_write  (),
      .scrub_output (),
      .scrub_address(),
      .ccm_aes_request(),
      .ccm_aes_reply(131'd0),
      .*
  );
  task tick;
    @(negedge clk);
  endtask
  task wait_clear;
    integer n;
    for (n = 0; n < 400 && !cleared; n++) tick();
    if(!cleared || result_valid || result !== 0 || dut.command_bundle !== 0 ||
           dut.arguments_fast !== 0 || dut.answer_bundle !== 0 || dut.local_aes8.core.result_reg !== 0)
      $fatal(1, "AES CDC physical erase incomplete");
  endtask
  reg [7:0] erased_redundant_byte;
  task check_key_erased;
    if ({dut.local_aes8.core.upstream.key.r0, dut.local_aes8.core.upstream.key.r1,
             dut.local_aes8.core.upstream.key.r2, dut.local_aes8.core.upstream.key.r3,
             dut.local_aes8.core.upstream.key.r4, dut.local_aes8.core.upstream.key.r5,
             dut.local_aes8.core.upstream.key.r6, dut.local_aes8.core.upstream.key.r7,
             dut.local_aes8.core.upstream.key.r8, dut.local_aes8.core.upstream.key.r9,
             dut.local_aes8.core.upstream.key.r10, dut.local_aes8.core.upstream.key.r11,
             dut.local_aes8.core.upstream.key.r12, dut.local_aes8.core.upstream.key.r13,
             dut.local_aes8.core.upstream.key.r14, dut.local_aes8.core.upstream.key.r15} !== 128'd0)
      $fatal(1, "AES upstream expanded key not erased");
    // Match the existing tb_frame_loopback zero_check contract: r_redun
    // holds the zero-key expansion byte, not literal zero.
    if (dut.local_aes8.core.upstream.key.r_redun !== erased_redundant_byte)
      $fatal(1, "AES redundant key byte depends on prior secret");
  endtask
  task stopped_reset(input integer mode);
    launch();
    repeat (3) tick();
    // Common reset may assert and deassert without either clock edge.
    // Cover source-only, fast-only and both stopped, including in-flight AES.
    if (mode != 1) run_source = 0;
    @(negedge fast_clk);
    if (mode != 0) run_fast = 0;
    #1 rst = 1;
    reset_n = 0;
    #1;
    if (dut.source_rst !== 1 || dut.reset_sync_fast !== 0 ||
            dut.request !== 0 || dut.ack !== 0 || dut.command_bundle !== 0 ||
            dut.arguments_fast !== 0 || result_valid !== 0 || cleared !== 0)
      $fatal(1, "stopped endpoint retained old request/ACK after common reset");
    #1 rst = 0;
    #1;
    if (mode != 1 && dut.source_rst !== 1) $fatal(1, "source reset released without local clocks");
    if (mode != 0 && dut.reset_sync_fast !== 0)
      $fatal(1, "fast reset released without local clocks");
    if (mode == 0) begin
      repeat (300) @(negedge fast_clk);
      if (dut.request !== 0 || dut.ack !== 0 || cleared !== 0)
        $fatal(1, "stopped source resurrected old mailbox request");
    end
    run_source = 1;
    if (mode != 0) begin
      repeat (300) begin
        tick();
        if (cleared || result_valid || dut.ack !== 0)
          $fatal(1, "stopped fast clock forged reset scrub ACK");
      end
    end
    run_fast = 1;
    wait_clear();
    check_key_erased();
    launch();
    for (integer n = 0; n < 100 && !result_valid; n++) tick();
    if (!result_valid || result !== 128'h69c4e0d86a7b0430d8cdb78070b4c55a)
      $fatal(1, "AES common-reset recovery KAT");
    reset_n = 0;
    wait_clear();
    check_key_erased();
  endtask
  task launch;
    reset_n = 1;
    tick();
    if (!ready) $fatal(1, "AES CDC not ready");
    next = 1;
    tick();
    next = 0;
  endtask
  initial begin
    repeat (4) tick();
    rst = 0;
    wait_clear();
    erased_redundant_byte = dut.local_aes8.core.upstream.key.r_redun;
    launch();
    for (integer n = 0; n < 100 && !result_valid; n++) tick();
    if (!result_valid || result !== 128'h69c4e0d86a7b0430d8cdb78070b4c55a)
      $fatal(1, "AES CDC FIPS-197 KAT");
    repeat (5) tick();
    if (result !== 128'h69c4e0d86a7b0430d8cdb78070b4c55a) $fatal(1, "AES CDC held result changed");
    launch();
    // The fast core has accepted work; revocation must drain then scrub.
    repeat (3) tick();
    @(negedge fast_clk);
    run_fast = 0;
    reset_n  = 0;
    repeat (300) begin
      tick();
      if (cleared || result_valid) $fatal(1, "stopped fast clock forged erasure");
    end
    run_fast = 1;
    wait_clear();
    launch();
    for (integer n = 0; n < 100 && !result_valid; n++) tick();
    if (!result_valid || result !== 128'h69c4e0d86a7b0430d8cdb78070b4c55a)
      $fatal(1, "AES CDC reuse after cancel");
    reset_n = 0;
    wait_clear();
    if (RESET_RELEASE) begin
      stopped_reset(0);
      stopped_reset(1);
      stopped_reset(2);
      $display(
          "PASS aes8_reset stopped_source stopped_fast stopped_both short_pulse no_stale_ACK expanded_key_scrub KAT_reuse");
    end
    $display("PASS aes8_cdc KAT hold inflight_cancel stopped_clock physical_scrub reuse");
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "AES CDC timeout");
  end
endmodule

// A cancelled LOAD has secret bytes but has never invoked AES. Its distinct
// clear token must still erase both RAMs; the old AES clear certificate is stale.
module tb_ccm_cdc_clear #(
    parameter RESET_RELEASE = 0
);
  reg clk = 0, fast_clk = 0, run_fast = 1, rst = 1, cancel = 0;
  always #62.5 clk = ~clk;
  always #6 if (run_fast) fast_clk = ~fast_clk;
  reg load_begin = 0, in_valid = 0, consume = 0;
  wire load_ready, in_ready, result_valid, quiescent;
  wire [1:0] result_status;
  reg  [1:0] reset_sync;
  always @(posedge clk or posedge rst)
    if (rst) reset_sync <= 0;
    else reset_sync <= {reset_sync[0], 1'b1};
  wire local_rst = RESET_RELEASE ? !reset_sync[1] : rst;
  sle_sec_ccm #(
      .SEPARATE_AES_RESET(RESET_RELEASE),
      .AES8(1),
      .FAST_AES(1),
      .STREAM_INPUT(1)
  ) dut (
      .clk(clk),
      .fast_clk(fast_clk),
      .rst(local_rst),
      .aes_reset(rst),
      .cancel(cancel),
      .load_begin(load_begin),
      .load_ready(load_ready),
      .decrypt(1'b0),
      .length(11'd17),
      .operation_id(64'd7),
      .key(128'd1),
      .nonce(104'd2),
      .expected_tag(32'd0),
      .finish_valid(1'b0),
      .finish_ready(),
      .finish_ok(1'b1),
      .in_valid(in_valid),
      .in_ready(in_ready),
      .in_data(8'ha5),
      .start(1'b0),
      .start_ready(),
      .reject(),
      .reject_reason(),
      .reject_id(),
      .result_valid(result_valid),
      .result_status(result_status),
      .result_id(),
      .result_length(),
      .result_tag(),
      .consume(consume),
      .out_valid(),
      .out_ready(1'b0),
      .out_data(),
      .out_last(),
      .clear_done(),
      .quiescent(quiescent),
      .sealed_tap(),
      .out_held_tap(),
      .out_last_tap(),
      .out_byte_tap(),
      .tag_tap()
  );
  task tick;
    @(negedge clk);
  endtask
  initial begin
    repeat (4) tick();
    rst = 0;
    for (integer n = 0; n < 100 && !quiescent; n++) tick();
    if (!load_ready) $fatal(1, "CCM initial fast erase");
    load_begin = 1;
    tick();
    load_begin = 0;
    in_valid   = 1;
    repeat (3) begin
      if (!in_ready) $fatal(1, "CCM load readiness");
      tick();
    end
    in_valid = 0;
    if (dut.input_mem[0] !== 8'ha5) $fatal(1, "CCM test actually loaded secret");
    @(negedge fast_clk);
    run_fast = 0;
    cancel   = 1;
    tick();
    cancel = 0;
    repeat (300) begin
      tick();
      if (result_valid || quiescent) $fatal(1, "stale clear ACK accepted");
    end
    run_fast = 1;
    for (integer n = 0; n < 100 && !result_valid; n++) tick();
    if (!result_valid || result_status != 2) $fatal(1, "CCM cancelled terminal");
    for (integer n = 0; n < 251; n++)
    if (dut.input_mem[n] !== 0 || dut.output_mem[n] !== 0) $fatal(1, "CCM RAM not erased");
    consume = 1;
    tick();
    consume = 0;
    for (integer n = 0; n < 100 && !quiescent; n++) tick();
    if (!quiescent) $fatal(1, "CCM consume clear acknowledgement");
    if (RESET_RELEASE) begin
      load_begin = 1;
      tick();
      load_begin = 0;
      in_valid   = 1;
      repeat (3) tick();
      in_valid = 0;
      @(negedge fast_clk);
      run_fast = 0;
      cancel   = 1;
      tick();
      cancel = 0;
      repeat (3) tick();
      // Re-install during an outstanding clear. Old clear_token/ACK
      // must not certify the newly installed session's startup scrub.
      rst = 1;
      tick();
      rst = 0;
      repeat (300) begin
        tick();
        if (quiescent || result_valid || load_ready)
          $fatal(1, "install accepted stale pre-reset clear certificate");
      end
      run_fast = 1;
      for (integer n = 0; n < 100 && !quiescent; n++) tick();
      if (!quiescent || result_valid || dut.key_reg !== 0)
        $fatal(1, "install reset did not return cleared idle");
      for (integer n = 0; n < 251; n++)
      if (dut.input_mem[n] !== 0 || dut.output_mem[n] !== 0)
        $fatal(1, "install failed actual RAM scrub");
      $display("PASS ccm_install inflight_clear stopped_fast no_stale_ACK actual_RAM_key_scrub");
    end
    $display("PASS ccm_cdc_clear partial_LOAD no_AES stopped_clock stale_token actual_RAM");
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "CCM CDC timeout");
  end
endmodule
