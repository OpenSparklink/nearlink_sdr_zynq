// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
// Synthesizable test/OOC composition of actual leaves. No second production
// owner is introduced: production integration must reuse the LMAC owner port.
// RX controls below occupy a real lease; they do not simulate an RX radio.
module secure_tx_seal_fixture #(
    parameter integer CONTEXT_COUNT = 1,
    parameter integer CAPACITY = 251,
    parameter FAST_AES = 0
) (
    input wire fast_clk,
    input wire switch_valid,
    input wire [2:0] switch_slot,
    output wire switch_accept,
    input wire first_sn,
    output wire candidate_sn,
    input wire clk,
    reset,
    live_valid,
    quiesce,
    destroy,
    input wire [63:0] live_connection,
    input wire security_install,
    input wire [127:0] session_key,
    input wire [63:0] session_iv,
    input wire [95:0] session_ref,
    input wire [38:0] session_counter,
    input wire session_direction,
    output wire security_accept,
    security_installed,
    clear_done,
    input wire owner_install,
    output wire owner_accept,
    owner_installed,
    quarantined,
    input wire job_valid,
    output wire job_ready,
    job_reject,
    input wire [63:0] job_id,
    job_connection,
    input wire [95:0] job_security,
    input wire [10:0] job_length,
    input wire plain_valid,
    plain_last,
    input wire [7:0] plain_data,
    output wire plain_ready,
    input wire result_ack,
    output wire result_valid,
    result_failed,
    output wire [63:0] result_id,
    output wire idle,
    empty,
    input wire prepare_valid,
    take_valid,
    joint_request,
    peer_nesn,
    input wire [63:0] prepare_id,
    take_id,
    output wire prepare_accept,
    take_accept,
    joint_commit,
    joint_reject,
    output wire current_valid,
    lookahead_valid,
    current_taken,
    current_sealed,
    output wire [63:0] current_id,
    lookahead_id,
    output wire [39:0] next_counter,
    input wire read_valid,
    read_slot,
    read_out_ready,
    input wire [63:0] read_id,
    input wire [10:0] read_index,
    output wire read_ready,
    read_out_valid,
    output wire [7:0] read_data,
    input wire retire_valid,
    retire_slot,
    access_settled,
    input wire [63:0] retire_id,
    output wire retire_ready,
    output wire [1:0] bank_valid,
    output wire [127:0] bank_ids,
    output wire [21:0] bank_lengths,
    output wire [77:0] bank_counters,
    input wire rx_request,
    rx_release,
    rx_reserved,
    tx_budget_known,
    time_healthy,
    input wire [63:0] now_tick,
    rx_start,
    tx_total_ticks,
    output wire [1:0] granted,
    output wire occupied
);
  wire [95:0] security_ref;
  wire installed_now;
  // Keep the source-side binding stable while the CPU-side key bank restores
  // the next slot, just as the transport's ownership mailbox does.
  reg held_installed;
  reg [95:0] held_ref;
  always @(posedge clk) begin
    if (!switch_valid) begin
      held_installed <= installed_now;
      held_ref <= security_ref;
    end
  end
  assign security_installed = switch_valid ? held_installed : installed_now;

  wire [127:0] tx_key;
  wire [ 63:0] tx_iv;
  wire [ 38:0] initial_tx_counter;
  wire tx_direction, revoking;
  wire commit_ready;
  wire [2:0] active_key_slot;
  reg committed;
  always @(posedge clk) committed <= !reset && security_install && commit_ready;
  assign security_accept = committed;
  wire security_switch_ready, tx_switch_ready, cache_switch_ready;
  wire drained = idle && !occupied && !rx_request && !job_valid;
  assign switch_accept = switch_valid && security_switch_ready && tx_switch_ready && cache_switch_ready;
  sle_io_security security (
      .context_switch_valid(switch_valid),
      .context_switch_slot(switch_slot),
      .context_switch_idle(drained && cache_switch_ready),
      .context_switch_ready(security_switch_ready),
      .clk(clk),
      .resetn(!reset),
      .bound(live_valid),
      .session_id(64'd11),
      .epoch(64'd12),
      .profile_gen(session_ref[95:64]),
      .context_valid(1'b1),
      .context_connection_id(live_connection),
      .commit_valid(security_install),
      .commit_ready(commit_ready),
      .commit_slot(active_key_slot),
      .commit_key(session_key),
      .commit_iv(session_iv),
      .commit_handle(session_ref[63:0]),
      .commit_connection(live_connection),
      .commit_rx_counter(39'd0),
      .commit_tx_counter(session_counter),
      .commit_tx_direction(session_direction),
      .erase_target(3'd0),
      .erase_slot(1'b0),
      .selected_slot(active_key_slot),
      .bank_busy(),
      .quiesce(quiesce),
      .destroy(destroy),
      .datapath_idle(empty && !occupied),
      .revoke_pending(revoking),
      .clear_done(clear_done),
      .installed(installed_now),
      .enabled(),
      .security_ref(security_ref),
      .rx_key(),
      .tx_key(tx_key),
      .rx_iv(),
      .tx_iv(tx_iv),
      .initial_rx_counter(),
      .initial_tx_counter(initial_tx_counter),
      .rx_direction(),
      .tx_direction(tx_direction)
  );
  wire owner_cancel, reserve_valid, reserve_ready, reserve_accept, reserve_reject;
  wire seal_valid, seal_accept, seal_reject;
  wire [63:0] reserve_id, seal_id;
  wire [38:0] reserve_counter, seal_counter;
  // The context probe observes the commit owner's counters by published ID.
  wire [38:0] current_counter, lookahead_counter;
  for (genvar bank = 0; bank < 2; bank++) begin : owner_counters
    wire [63:0] id = bank_ids[bank*64+:64];
    assign bank_counters[bank*39+:39] = !bank_valid[bank] ? 0 :
        current_valid && current_id == id ? current_counter :
        lookahead_valid && lookahead_id == id ? lookahead_counter : 0;
  end
  sle_lmac_tx_commit #(
      .ID_WIDTH(64),
      .CONTEXT_COUNT(CONTEXT_COUNT)
  ) owner (
      .context_switch_valid(switch_valid),
      .context_switch_slot(switch_slot),
      .context_switch_idle(drained && security_switch_ready && cache_switch_ready),
      .context_switch_ready(tx_switch_ready),
      .clk(clk),
      .reset(reset),
      .install_valid(owner_install),
      .install_context(live_connection),
      .install_counter({1'b0, initial_tx_counter}),
      .install_sn(first_sn),
      .live_valid(live_valid && security_installed),
      .live_context(live_connection),
      .cancel(owner_cancel),
      .freeze(1'b0),
      .install_ready(),
      .install_accept(owner_accept),
      .install_reject(),
      .reserve_valid(reserve_valid),
      .reserve_id(reserve_id),
      .reserve_context(live_connection),
      .reserve_ready(reserve_ready),
      .reserve_accept(reserve_accept),
      .reserve_reject(reserve_reject),
      .reserve_slot(),
      .reserve_counter(reserve_counter),
      .reserve_sn(),
      .seal_valid(seal_valid),
      .seal_id(seal_id),
      .seal_context(live_connection),
      .seal_counter(seal_counter),
      .seal_success(1'b1),
      .seal_accept(seal_accept),
      .seal_reject(seal_reject),
      .prepare_valid(prepare_valid),
      .prepare_id(prepare_id),
      .prepare_context(live_connection),
      .prepare_accept(prepare_accept),
      .prepare_reject(),
      .take_valid(take_valid),
      .take_id(take_id),
      .take_context(live_connection),
      .take_accept(take_accept),
      .take_reject(),
      .joint_request(joint_request),
      .rx_decision_valid(1'b1),
      .final_allow(1'b1),
      .peer_nesn(peer_nesn),
      .snapshot_current_valid(current_valid),
      .snapshot_current_id(current_id),
      .joint_context(live_connection),
      .joint_commit(joint_commit),
      .joint_reject(joint_reject),
      .joint_current_acked(),
      .joint_response(),
      .joint_selected_valid(),
      .joint_selected_is_lookahead(),
      .joint_selected_id(),
      .joint_selected_counter(),
      .joint_selected_sn(),
      .installed(owner_installed),
      .quarantined(quarantined),
      .exhausted(),
      .context_id(),
      .next_counter(next_counter),
      .tx_sn(),
      .current_valid(current_valid),
      .current_id(current_id),
      .current_context(),
      .current_counter(current_counter),
      .current_sn(candidate_sn),
      .current_sealed(current_sealed),
      .current_prepared(),
      .current_taken(current_taken),
      .lookahead_valid(lookahead_valid),
      .lookahead_id(lookahead_id),
      .lookahead_context(),
      .lookahead_counter(lookahead_counter),
      .lookahead_sn(),
      .lookahead_sealed(),
      .lookahead_prepared(),
      .lookahead_taken()
  );
  wire lease_request, lease_release, lease_settled;
  wire [63:0] lease_context;
  wire ccm_load, ccm_start, ccm_finish, ccm_in_valid, ccm_cancel, ccm_consume, ccm_out_ready;
  wire [ 10:0] ccm_length;
  wire [ 63:0] ccm_id;
  wire [127:0] ccm_key;
  wire [103:0] ccm_nonce;
  wire [  7:0] ccm_in_data;
  wire [1:0] quiet, lr, sr, fr, ir, rj, rv, ov, ol;
  wire [  3:0] status;
  wire [127:0] result_ids;
  wire [ 21:0] lengths;
  wire [ 63:0] tags;
  wire [ 15:0] bytes_out;
  sle_sec_tx_seal #(
      .CAPACITY(CAPACITY),
      .CONTEXT_COUNT(CONTEXT_COUNT)
  ) sealer (
      .context_switch_valid(switch_accept),
      .context_switch_slot(switch_slot),
      .context_switch_idle(drained),
      .context_switch_ready(cache_switch_ready),
      .clk(clk),
      .reset(reset),
      .live_valid(live_valid),
      .security_installed(security_installed),
      .quiesce(quiesce),
      .destroy(revoking),
      .live_connection(live_connection),
      .security_ref(switch_valid ? held_ref : security_ref),
      .tx_key(tx_key),
      .tx_iv(tx_iv),
      .tx_direction(tx_direction),
      .job_valid(job_valid),
      .job_ready(job_ready),
      .job_reject(job_reject),
      .job_id(job_id),
      .job_connection(job_connection),
      .job_security(job_security),
      .job_length(job_length),
      .plain_valid(plain_valid),
      .plain_ready(plain_ready),
      .plain_data(plain_data),
      .plain_last(plain_last),
      .result_valid(result_valid),
      .result_failed(result_failed),
      .result_id(result_id),
      .result_ack(result_ack),
      .idle(idle),
      .empty(empty),
      .owner_cancel(owner_cancel),
      .reserve_valid(reserve_valid),
      .reserve_id(reserve_id),
      .reserve_ready(reserve_ready),
      .reserve_accept(reserve_accept),
      .reserve_reject(reserve_reject),
      .reserve_counter(reserve_counter),
      .seal_valid(seal_valid),
      .seal_id(seal_id),
      .seal_counter(seal_counter),
      .seal_accept(seal_accept),
      .seal_reject(seal_reject),
      .current_id(current_id),
      .lookahead_id(lookahead_id),
      .current_valid(current_valid),
      .lookahead_valid(lookahead_valid),
      .read_valid(read_valid),
      .read_slot(read_slot),
      .read_id(read_id),
      .read_index(read_index),
      .read_ready(read_ready),
      .read_out_valid(read_out_valid),
      .read_out_ready(read_out_ready),
      .read_data(read_data),
      .retire_valid(retire_valid),
      .retire_slot(retire_slot),
      .retire_id(retire_id),
      .access_settled(access_settled),
      .retire_ready(retire_ready),
      .bank_valid(bank_valid),
      .bank_ids(bank_ids),
      .bank_lengths(bank_lengths),
      .bank_counters(),
      .lease_request(lease_request),
      .lease_release(lease_release),
      .lease_settled(lease_settled),
      .lease_context(lease_context),
      .granted(granted[1]),
      .ccm_quiescent(quiet[1]),
      .ccm_load(ccm_load),
      .ccm_start(ccm_start),
      .ccm_finish(ccm_finish),
      .ccm_in_valid(ccm_in_valid),
      .ccm_cancel(ccm_cancel),
      .ccm_consume(ccm_consume),
      .ccm_out_ready(ccm_out_ready),
      .ccm_length(ccm_length),
      .ccm_id(ccm_id),
      .ccm_key(ccm_key),
      .ccm_nonce(ccm_nonce),
      .ccm_in_data(ccm_in_data),
      .ccm_load_ready(lr[1]),
      .ccm_start_ready(sr[1]),
      .ccm_finish_ready(fr[1]),
      .ccm_in_ready(ir[1]),
      .ccm_reject(rj[1]),
      .ccm_result_valid(rv[1]),
      .ccm_out_valid(ov[1]),
      .ccm_out_last(ol[1]),
      .ccm_status(status[3:2]),
      .ccm_result_id(result_ids[127:64]),
      .ccm_result_length(lengths[21:11]),
      .ccm_tag(tags[63:32]),
      .ccm_out_data(bytes_out[15:8])
  );
  sle_sec_shared_ccm #(
      .ID_WIDTH(64),
      .CAPACITY(CAPACITY),
      .AES8(1),
      .FAST_AES(FAST_AES),
      .PAIRED_BLOCKS(FAST_AES)
  ) shared (
      .fast_clk(fast_clk),
      .clk(clk),
      .reset(reset),
      .live_valid(live_valid && security_installed && !revoking),
      .live_context(live_connection),
      .lease_request({lease_request, rx_request}),
      .lease_release({lease_release, rx_release}),
      .access_settled({lease_settled, 1'b1}),
      .lease_context({lease_context, live_connection}),
      .rx_reserved(rx_reserved),
      .tx_budget_known(tx_budget_known),
      .time_healthy(time_healthy),
      .now_tick(now_tick),
      .rx_start(rx_start),
      .tx_total_ticks(tx_total_ticks),
      .granted(granted),
      .quiescent(quiet),
      .occupied(occupied),
      .owner(),
      .poisoned(),
      .load_begin({ccm_load, 1'b0}),
      .start({ccm_start, 1'b0}),
      .finish_valid({ccm_finish, 1'b0}),
      .finish_ok(2'b10),
      .decrypt(2'b00),
      .in_valid({ccm_in_valid, 1'b0}),
      .cancel({ccm_cancel, 1'b0}),
      .consume({ccm_consume, 1'b0}),
      .out_ready({ccm_out_ready, 1'b0}),
      .length({ccm_length, 11'd0}),
      .operation_id({ccm_id, 64'd0}),
      .key({ccm_key, 128'd0}),
      .nonce({ccm_nonce, 104'd0}),
      .expected_tag(64'd0),
      .in_data({ccm_in_data, 8'd0}),
      .load_ready(lr),
      .start_ready(sr),
      .finish_ready(fr),
      .in_ready(ir),
      .reject(rj),
      .result_valid(rv),
      .out_valid(ov),
      .out_last(ol),
      .result_status(status),
      .result_id(result_ids),
      .result_length(lengths),
      .result_tag(tags),
      .out_data(bytes_out)
  );
endmodule

`ifndef SYNTHESIS
module tb_sec_tx_seal #(
    parameter integer CAPACITY = 251,
    parameter FAST_AES = CAPACITY > 251
);
  localparam BANK_BYTES = CAPACITY <= 251 ? 256 : CAPACITY <= 1532 ? 1536 : 2048;
  reg fast_clk = 0;
  always #2 fast_clk = ~fast_clk;
  reg clk = 0, reset = 1, live_valid = 1, quiesce = 0, destroy = 0;
  always #5 clk = ~clk;
  reg [63:0] live_connection = 13;
  reg security_install = 0, owner_install = 0;
  reg [127:0] session_key;
  reg [ 63:0] session_iv;
  wire security_accept, security_installed, clear_done;
  wire owner_accept, owner_installed, quarantined;
  reg job_valid = 0;
  wire job_ready, job_reject;
  reg [63:0] job_id = 1, job_connection = 13;
  localparam [95:0] SESSION_REF = {32'h12345678, 64'h4000000000000010};
  reg [95:0] job_security = SESSION_REF;
  reg [10:0] job_length;
  reg plain_valid = 0, plain_last = 0;
  reg [7:0] plain_data = 0;
  wire plain_ready;
  reg result_ack = 0;
  wire result_valid, result_failed, idle, empty;
  wire [63:0] result_id;
  reg prepare_valid = 0, take_valid = 0, joint_request = 0, peer_nesn = 0;
  reg [63:0] prepare_id = 1, take_id = 1;
  wire prepare_accept, take_accept, joint_commit, joint_reject;
  wire current_valid, lookahead_valid, current_taken, current_sealed;
  wire [63:0] current_id, lookahead_id;
  wire [39:0] next_counter;
  reg read_valid = 0, read_slot = 0, read_out_ready = 0;
  reg [63:0] read_id = 1;
  reg [10:0] read_index = 0;
  wire read_ready, read_out_valid;
  wire [7:0] read_data;
  reg retire_valid = 0, retire_slot = 0, access_settled = 1;
  reg [63:0] retire_id = 1;
  wire retire_ready;
  wire [1:0] bank_valid;
  wire [127:0] bank_ids;
  wire [21:0] bank_lengths;
  wire [77:0] bank_counters;
  reg rx_request = 0, rx_release = 0, rx_reserved = 0, tx_budget_known = 1, time_healthy = 1;
  reg [63:0] now_tick = 100, rx_start = 1000, tx_total_ticks = 10000;
  wire [1:0] granted;
  wire occupied;
  reg [39:0] initial_counter;
  reg [103:0] initial_nonce;
  secure_tx_seal_fixture #(
      .FAST_AES(FAST_AES),
      .CAPACITY(CAPACITY)
  ) dut (
      .session_ref(SESSION_REF),
      .session_counter(initial_counter[38:0]),
      .session_direction(initial_nonce[71]),
      .switch_valid(1'b0),
      .switch_slot(3'd0),
      .switch_accept(),
      .first_sn(1'b0),
      .candidate_sn(),
      .*
  );
  reg [7:0] v[0:32+2*CAPACITY], vn[0:32+2*CAPACITY];
  integer n, i, checks = 0, cases = 0, cycles = 0, load_count = 0, seal_count = 0;
  integer lease_cycles = 0, max_lease_cycles = 0;
  string vector_path, next_path;
  task ck(input bit good, input string message);
    checks++;
    if (!good) $fatal(1, "SECURE TX length=%0d case=%0d cycle=%0d: %s", n, cases, cycles, message);
  endtask
  if (FAST_AES && CAPACITY == 1520) begin : check_scrub
    integer words = 0;
    always @(posedge fast_clk) begin
      if (dut.shared.core.fast_scrub_write) begin
        ck(dut.shared.core.fast_scrub_address === words, "consecutive fast scrub words");
        words++;
      end else if (words != 0) begin
        ck(words == 190, "all eight bytes scrubbed per fast clock");
        words = 0;
      end
    end
    for (genvar half = 0; half < 2; half++) begin : check_half
      always @(posedge dut.shared.core.quiescent)
        for (integer word = 0; word < 190; word++)
          ck(
              dut.shared.core.striped_memory.word_ram[half].input_ram.mem[word] === 0 &&
             dut.shared.core.striped_memory.word_ram[half].output_ram.mem[word] === 0,
              "both long CCM memories erased before reuse");
    end
  end
  reg [38:0] reserved;
  task tick;
    reg tracked, sealing, leased;
    reg [39:0] before_count;
    #1;
    tracked = owner_installed && !reset;
    sealing = dut.seal_accept;
    before_count = next_counter;
    leased = granted[1];
    if (leased) lease_cycles++;
    if (dut.ccm_load && dut.lr[1]) load_count++;
    if (dut.reserve_accept) reserved = dut.reserve_counter;
    if (sealing) begin
      ck(dut.seal_counter === reserved && reserved == before_count,
         "seal uses the accepted owner reservation");
      seal_count++;
    end
    @(posedge clk) #1;
    cycles++;
    if (leased && !granted[1]) begin
      if (lease_cycles > max_lease_cycles) max_lease_cycles = lease_cycles;
      ck(lease_cycles <= tx_total_ticks, "finite supplied service fits its admitted lease budget");
      lease_cycles = 0;
    end
    if (tracked)
      ck(next_counter == before_count + sealing, "only cache/owner seal advances counter");
  endtask
  task init;
    reset = 1;
    quiesce = 0;
    destroy = 0;
    live_valid = 1;
    job_valid = 0;
    plain_valid = 0;
    result_ack = 0;
    rx_request = 0;
    rx_release = 0;
    rx_reserved = 0;
    tx_budget_known = 1;
    tick();
    tick();
    reset = 0;
    repeat (2 * BANK_BYTES) tick();
    ck(dut.sealer.cache.idle && $size(dut.sealer.cache.mem) == 2 * BANK_BYTES,
       "reset walk covers exactly two physical banks");
    repeat (8) tick();
    security_install = 1;
    tick();
    security_install = 0;
    ck(security_accept && security_installed, "real SECURITY installation");
    ck(!job_ready, "no job admission before owner installation");
    owner_install = 1;
    #1;
    ck(owner_accept, "owner accepts SECURITY initial counter");
    tick();
    owner_install = 0;
    #1;
    ck(next_counter == initial_counter && job_ready, "initial owner/cache ready");
  endtask
  task submit(input integer id);
    cases++;
    job_id = id;
    #1;
    ck(job_ready, "job admission ready");
    job_valid = 1;
    tick();
    job_valid = 0;
    ck(!job_reject && !job_ready, "job retained");
  endtask
  task feed(input bit bad_terminal);
    integer k;
    for (k = 0; k < (bad_terminal ? 1 : n); k++) begin
      while (!plain_ready) tick();
      plain_data  = v[33+k];
      plain_last  = (k == n - 1) ^ bad_terminal;
      plain_valid = 1;
      tick();
      plain_valid = 0;
      if (k % 3 == 0) tick();
    end
    plain_last = 0;
  endtask
  task result_check(input bit failure);
    integer t;
    t = 0;
    while (!result_valid && t < 20000) begin
      tick();
      t++;
    end
    ck(result_valid && result_failed == failure && result_id == job_id, $sformatf(
       "durable result after drain action=%h cache=%d ccm=%d failed=%b grant=%b",
       dut.sealer.action,
       dut.sealer.cache.state,
       dut.shared.core.state,
       dut.sealer.failed,
       granted
       ));
    ck(!occupied && dut.shared.core.quiescent, "shared lease released and AES scrubbed");
    repeat (3) begin
      tick();
      ck(result_valid && result_id == job_id, "result held until ACK");
    end
    result_ack = 1;
    tick();
    result_ack = 0;
    tick();
  endtask
  task read_bank(input bit slot, input integer id, input bit next_vector);
    integer k;
    reg [7:0] expected;
    read_slot = slot;
    read_id   = id;
    ck(bank_counters[slot*39+:39] == initial_counter + next_vector,
       "published owner counter follows candidate ID");
    read_index = n + 4;
    #1;
    ck(!read_ready, "index past final MIC byte denied");
    for (k = 0; k < n + 4; k++) begin
      read_index = k;
      read_valid = 1;
      #1;
      ck(read_ready, "immutable bank addressed by exact id");
      tick();
      read_valid = 0;
      expected = k < n ? (next_vector ? vn[33+n+k] : v[33+n+k]) :
                (next_vector ? vn[29+k-n] : v[29+k-n]);
      ck(dut.sealer.cache.mem[slot*BANK_BYTES+k] === expected, "physical wire stride");
      ck(read_out_valid && read_data === expected, $sformatf(
         "ciphertext/MIC byte %0d got=%h want=%h", k, read_data, expected));
      tick();
      ck(read_out_valid && read_data === expected, "cache read holds under backpressure");
      read_out_ready = 1;
      tick();
      read_out_ready = 0;
    end
  endtask
  task cleared;
    integer k;
    ck(bank_valid == 0 && empty, $sformatf(
       "all private banks drained banks=%b empty=%b action=%h cache=%d pending=%b grant=%b",
       bank_valid,
       empty,
       dut.sealer.action,
       dut.sealer.cache.state,
       dut.sealer.cache.read_pending,
       granted
       ));
    ck(dut.sealer.counter_hold === 0, "pending counter erased");
    for (k = 0; k < 2 * BANK_BYTES; k++) ck(dut.sealer.cache.mem[k] === 0, "physical cache scrub");
  endtask
  task teardown;
    integer t;
    destroy = 1;
    tick();
    destroy = 0;
    t = 0;
    while (security_installed && t < 2000) begin
      tick();
      t++;
    end
    ck(!security_installed && dut.tx_key == 0 && dut.tx_iv == 0,
       "SECURITY erases only after consumers drain");
    cleared();
    ck(!job_ready, "destroyed session cannot reuse a nonce");
  endtask
  // Exercise both complete wire banks under an explicit long-frame lease.
  // The original short-profile watchdog and all of its tests remain separate.
  task long_frames;
    integer k;
    tx_total_ticks = CAPACITY + 540 + 2 * n + 359 * ((n + 15) / 16) + 2 * n + n / 3 + CAPACITY + 32;
    init();
    for (k = 1; k <= 2; k++) begin
      submit(k);
      feed(0);
      while (!result_valid) tick();
      result_check(0);
      ck(next_counter == initial_counter + k, "long seal advances counter once");
      read_bank(k == 2, k, k == 2);
    end
    read_bank(0, 1, 0);
    ck(load_count == 2 && seal_count == 2, "no re-encryption on long replay");
    destroy = 1;
    tick();
    destroy = 0;
    while (security_installed) tick();
    cleared();
    $display("PASS long TX seal length=%0d lease=%0d checks=%0d", n, max_lease_cycles, checks);
  endtask
  initial begin
    if (!$value$plusargs(
            "length=%d", n
        ) || !$value$plusargs(
            "vector=%s", vector_path
        ) || !$value$plusargs(
            "next=%s", next_path
        ))
      $fatal(1, "missing vector arguments");
    $readmemh(vector_path, v, 0, 32 + 2 * n);
    $readmemh(next_path, vn, 0, 32 + 2 * n);
    initial_nonce = 0;
    for (i = 0; i < 13; i++) initial_nonce = {initial_nonce[95:0], v[16+i]};
    initial_counter = {
      1'b0,
      initial_nonce[70:64],
      initial_nonce[79:72],
      initial_nonce[87:80],
      initial_nonce[95:88],
      initial_nonce[103:96]
    };
    job_length = n;
    for (i = 0; i < 16; i++) session_key[127-8*i-:8] = v[i];
    for (i = 0; i < 8; i++) session_iv[63-8*i-:8] = v[21+i];
    if (CAPACITY > 251) begin
      ck(n > 251 && n <= CAPACITY, "long wire profile");
      long_frames();
      $finish;
    end
    init();
    cases++;
    job_security[95] = ~job_security[95];
    job_valid = 1;
    tick();
    job_valid = 0;
    ck(job_reject && !current_valid && next_counter == initial_counter,
       "full-width stale SECURITY rejected");
    job_security[95] = ~job_security[95];
    tick();
    tx_budget_known = 0;
    submit(1);
    repeat (20) begin
      tick();
      ck(!occupied && !result_valid && next_counter == initial_counter,
         "unknown TX budget waits without false completion");
    end
    tx_budget_known = 1;
    rx_reserved = 1;
    repeat (20) begin
      tick();
      ck(!occupied && !result_valid, "insufficient deadline rejects TX lease");
    end
    rx_request = 1;
    while (!granted[0]) tick();
    rx_reserved = 0;
    repeat (20) begin
      tick();
      ck(granted == 1 && !plain_ready && !result_valid, "RX nonpreemptive lease excludes TX");
    end
    rx_request = 0;
    rx_release = 1;
    tick();
    rx_release = 0;
    while (!plain_ready) tick();
    ck(dut.ccm_nonce == initial_nonce,
       "nonce from owner's reserved LE39 counter and SECURITY IV/direction");
    quiesce = 1;
    feed(0);
    result_check(0);
    ck(next_counter == initial_counter + 1 && bank_valid == 1 && current_sealed,
       "first actual seal commits once");
    read_bank(0, 1, 0);
    read_bank(0, 1, 0);
    ck(!job_ready && next_counter == initial_counter + 1 && load_count == 1,
       "QUIESCE/retransmission preserve count and ciphertext");
    quiesce = 0;
    tick();
    submit(2);
    feed(0);
    result_check(0);
    ck(
        bank_valid == 3 && current_id == 1 && lookahead_id == 2 && next_counter == initial_counter+2,
        "lookahead seals with next counter");
    read_bank(1, 2, 1);
    prepare_valid = 1;
    prepare_id = 1;
    #1;
    ck(prepare_accept, "prepare current");
    tick();
    prepare_valid = 0;
    prepare_valid = 1;
    prepare_id = 2;
    #1;
    ck(prepare_accept, "prepare lookahead");
    tick();
    prepare_valid = 0;
    peer_nesn = 1;
    joint_request = 1;
    #1;
    ck(joint_reject && !joint_commit, "ACK before actual take denied");
    tick();
    joint_request = 0;
    retire_valid = 1;
    retire_slot = 0;
    retire_id = 1;
    #1;
    ck(!retire_ready, "referenced bank cannot retire");
    tick();
    retire_valid = 0;
    take_valid = 1;
    take_id = 1;
    #1;
    ck(take_accept, "actual take accepted");
    tick();
    take_valid = 0;
    joint_request = 1;
    #1;
    ck(joint_commit, "qualified ACK commits");
    tick();
    joint_request = 0;
    ck(current_id == 2 && !lookahead_valid && !current_taken && next_counter == initial_counter + 2,
       "promotion preserves count and identity");
    read_bank(1, 2, 1);
    retire_valid = 1;
    #1;
    ck(retire_ready, "acked bank may retire");
    tick();
    retire_valid = 0;
    while (!idle) tick();
    ck(bank_valid == 2, "retirement preserves current bank");
    for (i = 0; i < 256; i++) ck(dut.sealer.cache.mem[i] === 0, "retired bank physically scrubbed");
    ck(load_count == 2 && seal_count == 2, "retransmit/promotion do not re-encrypt");
    $display("TX_SEAL_OCCUPANCY length=%0d max_lease_cycles=%0d input_gap=one_per_three_bytes", n,
             max_lease_cycles);
    teardown();
    init();
    submit(3);
    feed(1);
    result_check(1);
    ck(quarantined && next_counter == initial_counter && !job_ready,
       "malformed terminal poisons session without advancing count");
    cleared();
    teardown();
    init();
    submit(4);
    while (!plain_ready) tick();
    plain_valid = 1;
    plain_data  = v[33];
    plain_last  = n == 1;
    tick();
    plain_valid = 0;
    destroy = 1;
    tick();
    destroy = 0;
    result_check(1);
    while (security_installed) tick();
    cleared();
    ck(next_counter == initial_counter && !job_ready,
       "in-flight destroy drains without nonce retry");
    init();
    tx_budget_known = 0;
    submit(5);
    repeat (8) tick();
    destroy = 1;
    tick();
    destroy = 0;
    result_check(1);
    while (security_installed) tick();
    cleared();
    ck(!occupied && next_counter == initial_counter,
       "cancel before lease drains cache reservation");
    $display("PASS tx_seal length=%0d cases=%0d checks=%0d cycles=%0d", n, cases, checks, cycles);
    $finish;
  end
  initial begin
    #20000000;
    $fatal(1, "TX seal integration deadline");
  end
endmodule

// The transport emits a full 2048-address walk even for compact banks.
module tb_tx_wire_erase;
  reg clk = 0, reset = 1, erase_write = 0;
  reg [14:0] erase_address = 0;
  always #5 clk = ~clk;
  sle_lmac_tx_wire_cache #(
      .C(1520),
      .ID_WIDTH(16),
      .RESIDENT_CACHE(1),
      .CONTEXT_COUNT(8)
  ) dut (
      .clk(clk),
      .reset(reset),
      .cancel(1'b0),
      .freeze(1'b0),
      .live_valid(1'b0),
      .begin_valid(1'b0),
      .result_valid(1'b0),
      .out_valid(1'b0),
      .retire_valid(1'b0),
      .read_valid(1'b0),
      .context_prefetch(1'b0),
      .context_switch_valid(1'b0),
      .erase_write(erase_write),
      .erase_address(erase_address)
  );
  initial begin
    @(negedge clk);
    reset = 0;
    if ($size(dut.mem) != 24576 || $bits(dut.candidate_directory.rows[0]) != 192)
      $fatal(1, "long wire memory dimensions");
    repeat (24576) @(negedge clk);
    if (!dut.idle) $fatal(1, "full cache scrub duration");
    for (integer i = 0; i < 24576; i++) begin
      if (dut.mem[i] !== 0) $fatal(1, "reset residue %0d", i);
      dut.mem[i] = 8'hff;
    end
    erase_write = 1;
    for (integer bank = 0; bank < 16; bank++) begin
      for (integer offset = 0; offset < 2048; offset++) begin
        erase_address = bank * 2048 + offset;
        @(negedge clk);
      end
      for (integer i = 0; i < 1536; i++) begin
        if (dut.mem[bank*1536+i] !== 0) $fatal(1, "bank %0d residue %0d", bank, i);
        if (bank < 15 && dut.mem[(bank+1)*1536+i] !== 8'hff)
          $fatal(1, "bank %0d erase spilled at offset %0d", bank, i);
      end
    end
    $display("PASS wire erase banks=16 stride=1536 physical=24576");
    $finish;
  end
endmodule

module tb_tx_seal_model;
  reg clk = 0, reset = 1;
  always #5 clk = ~clk;
  reg request, reserved, granted, load_ready, start_ready, last_byte, finish_ready;
  reg sealed, quiet, cache_idle, acknowledge, fault;
  wire [15:0] action;
  tx_seal_sle_tx_seal_control dut (
      .clk_enable(1'b1),
      .ce_out(),
      .*
  );
  string path;
  integer fd, count = 0, fields, wanted, a[0:11], k;
  initial begin
    if (!$value$plusargs("VECTORS=%s", path)) $fatal(1, "missing model vectors");
    fd = $fopen(path, "r");
    if (!fd) $fatal(1, "cannot read model vectors");
    {request,reserved,granted,load_ready,start_ready,last_byte,finish_ready,sealed,quiet,cache_idle,acknowledge,fault} = 0;
    repeat (2) @(negedge clk);
    reset = 0;
    while (!$feof(
        fd
    )) begin
      for (k = 0; k < 12; k++) begin
        fields = $fscanf(fd, "%d", a[k]);
        if (fields != 1) $fatal(1, "malformed model input");
      end
      fields = $fscanf(fd, "%d\n", wanted);
      if (fields != 1) $fatal(1, "malformed model output");
      request = a[0];
      reserved = a[1];
      granted = a[2];
      load_ready = a[3];
      start_ready = a[4];
      last_byte = a[5];
      finish_ready = a[6];
      sealed = a[7];
      quiet = a[8];
      cache_idle = a[9];
      acknowledge = a[10];
      fault = a[11];
      #1;
      if (action !== wanted[15:0])
        $fatal(1, "model/HDL mismatch cycle=%0d actual=%h expected=%h", count, action, wanted);
      count++;
      @(negedge clk);
    end
    $fclose(fd);
    if (count != 27) $fatal(1, "missing model cases");
    $display("PASS tx_seal_model cycles=%0d", count);
    $finish;
  end
endmodule
`endif
