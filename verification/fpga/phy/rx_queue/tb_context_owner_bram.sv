// SPDX-License-Identifier: AGPL-3.0-only
module tb_context_owner_bram;
  reg clk = 0;
  always #5 clk = !clk;
  wire [3:0] done;
  for (genvar i = 0; i < 4; i++) begin : modes
    context_owner_case #(
        .COUNTERS (i / 2),
        .DIRECTORY(i % 2)
    ) scenario (
        .clk (clk),
        .done(done[i])
    );
  end
  initial begin
    wait (&done);
    $display("PASS BRAM context owner: 8 slots, counters and duplicate directory on/off");
    $finish;
  end
  initial #30000 $fatal(1, "context owner timeout");
endmodule

module context_owner_case #(
    parameter COUNTERS  = 0,
    parameter DIRECTORY = 0
) (
    input  wire clk,
    output reg  done = 0
);
  reg reset = 1, request = 0, install = 0, erase = 0;
  reg [2:0] target = 0;
  reg [15:0] connection = 0, frame = 0, operation = 0;
  reg reserve = 0, seal = 0, prepare = 0, take = 0;
  reg [38:0] seal_counter = 0;
  reg receive = 0, byte_valid = 0, finish_rx = 0, copy = 0, allow = 0, retire = 0;
  reg [10:0] byte_index = 0;
  reg [ 7:0] byte_data = 0;
  reg sn = 0, nesn = 0;
  wire switch_ready, accept, install_accept, installed, quarantined;
  wire [2:0] selected;
  wire reserve_accept, seal_accept, prepare_accept, take_accept;
  wire current_taken, current_prepared, next_valid, next_prepared;
  wire [15:0] current_id, next_id, selected_id, acked_id;
  wire rx_accept, rx_ready, commit, is_new, acked, promote, result_valid, duplicate_rx;
  wire [1:0] delivery;
  wire [38:0] reservation_counter, operation_counter;
  wire [39:0] rx_counter, tx_counter;
  wire [63:0] seq;
  localparam [10:0] WIRE_LENGTH = COUNTERS ? 5 : 1;
  function automatic [15:0] binding(input [2:0] slot);
    return {1'b1, slot, 12'h135};
  endfunction
  function automatic [15:0] first_id(input [2:0] slot);
    return {1'b1, slot, 12'hace};
  endfunction
  wire [38:0] rx_seed = COUNTERS ? {1'b1, 35'd0, selected} : 0;
  wire [38:0] tx_seed = COUNTERS ? {2'b11, 34'd0, selected} : 0;

  sle_lmac_plain_owner #(
      .ID_WIDTH(16),
      .CONTEXT_COUNT(8),
      .BRAM_CONTEXT(1),
      .SECURITY_COUNTERS(COUNTERS),
      .CHECK_DUPLICATE_IN_HW(DIRECTORY),
      .MIC_BYTES(COUNTERS ? 4 : 0),
      .HISTORY_ERASE(1)
  ) dut (
      .clk(clk),
      .reset(reset),
      .freeze(1'b0),
      .cancel(1'b0),
      .erase_valid(1'b0),
      .erase_slot(3'd0),
      .history_write_zero(erase),
      .history_address(12'd0),
      .security_enabled(COUNTERS != 0),
      .live_valid(1'b1),
      .live_connection(connection),
      .install_valid(install),
      .install_connection(connection),
      .initial_rx_sn(selected[0]),
      .initial_tx_sn(selected[0]),
      .initial_rx_counter(rx_seed),
      .initial_tx_counter(tx_seed),
      .auth_status(2'd0),
      .install_accept(install_accept),
      .installed(installed),
      .quarantined(quarantined),
      .context_switch_valid(request),
      .context_switch_idle(1'b1),
      .context_switch_slot(target),
      .context_switch_ready(switch_ready),
      .context_switch_accept(accept),
      .context_slot(selected),
      .reserve_valid(reserve),
      .reserve_id(frame),
      .reserve_accept(reserve_accept),
      .reserve_counter(reservation_counter),
      .seal_valid(seal),
      .seal_id(frame),
      .seal_counter(seal_counter),
      .seal_success(1'b1),
      .seal_accept(seal_accept),
      .prepare_valid(prepare),
      .prepare_id(frame),
      .prepare_accept(prepare_accept),
      .take_valid(take),
      .take_id(frame),
      .take_accept(take_accept),
      .current_id(current_id),
      .current_prepared(current_prepared),
      .current_taken(current_taken),
      .lookahead_valid(next_valid),
      .lookahead_id(next_id),
      .lookahead_prepared(next_prepared),
      .rx_valid(receive),
      .rx_ready(rx_ready),
      .rx_accept(rx_accept),
      .rx_id(operation),
      .rx_protocol(16'hce31),
      .rx_length(WIRE_LENGTH),
      .rx_empty(1'b0),
      .peer_sn(sn),
      .peer_nesn(nesn),
      .result_reserved(1'b1),
      .delivery_reserved(1'b1),
      .delivery_slot(1'b0),
      .byte_valid(byte_valid),
      .byte_index(byte_index),
      .byte_data(byte_data),
      .crc_valid(finish_rx),
      .crc_ok(1'b1),
      .copy_take(copy),
      .copy_last(copy),
      .final_allow(allow),
      .decision_new(is_new),
      .joint_commit(commit),
      .current_acked(acked),
      .selected_is_lookahead(promote),
      .selected_id(selected_id),
      .result_valid(result_valid),
      .result_acked_id(acked_id),
      .result_duplicate(duplicate_rx),
      .result_release(retire),
      .private_settled(1'b1),
      .consume_valid(retire),
      .consume_slot(1'b0),
      .consume_id(operation),
      .access_settled(1'b1),
      .delivery_valid(delivery),
      .rx_operation_counter(operation_counter),
      .rx_next_counter(rx_counter),
      .tx_next_counter(tx_counter),
      .link_state_seq(seq)
  );

  task automatic check(input logic ok, input string what);
    if (ok !== 1'b1)
      $fatal(
          1,
          "%s slot=%0d counters=%0d directory=%0d t=%0t",
          what,
          selected,
          COUNTERS,
          DIRECTORY,
          $time
      );
  endtask
  task automatic tick;
    @(posedge clk);
    #1;
  endtask

  task automatic switch_to(input logic [2:0] dest);
    reg [2:0] old;
    old = selected;
    target = dest;
    request = 1;
    #1;
    check(switch_ready && !accept && !dut.tx.context_switch_accept, "start writes outgoing slot");
    tick();
    // Exercise both a held request and a pulse followed by a different address.
    if (!dest[0]) begin
      request = 0;
      target  = old;
    end
    #1;
    check(!switch_ready && accept && dut.tx.context_switch_accept && !rx_ready,
          "load phase jointly acknowledges, admission closed");
    check(selected == old && dut.tx.context_slot == old, "old slot held until completion edge");
    tick();
    request = 0;
    connection = binding(dest);
    #1;
    check(!accept && selected == dest && dut.tx.context_slot == dest && !quarantined,
          "selected identities change together at completion");
  endtask

  task automatic candidate(input logic [15:0] id, input bit is_next);
    frame   = id;
    reserve = 1;
    #1;
    seal_counter = reservation_counter;
    check(reserve_accept && seal_counter == (COUNTERS ? tx_seed + is_next : 0), "reserve");
    tick();
    reserve = 0;
    seal = 1;
    #1;
    check(seal_accept, "seal");
    tick();
    seal = 0;
    prepare = 1;
    #1;
    check(prepare_accept, "prepare");
    tick();
    prepare = 0;
    if (!is_next) begin
      take = 1;
      #1;
      check(take_accept, "physical take");
      tick();
      take = 0;
    end
  endtask

  task automatic packet(input bit retry_packet);
    operation = first_id(selected) + (retry_packet ? 3 : 2);
    sn = selected[0];
    nesn = selected[0] ^ retry_packet;
    receive = 1;
    #1;
    check(rx_accept, "RX accepts frame");
    tick();
    receive = 0;
    check(operation_counter == rx_seed, "RX counter on original or duplicate");
    for (integer b = 0; b < WIRE_LENGTH; b++) begin
      byte_valid = 1;
      byte_index = b;
      byte_data  = 8'h31 + selected * 7 + b;
      tick();
    end
    byte_valid = 0;
    tick();  // Drain synchronous comparison of the last wire byte.
    finish_rx = 1;
    tick();
    finish_rx = 0;
    if (!retry_packet) begin
      copy = 1;
      tick();
      copy = 0;
    end
    allow = 1;
    #1;
    check(
        commit && is_new == !retry_packet && acked == retry_packet && promote == retry_packet
          && selected_id == first_id(
        selected) + retry_packet, "atomic RX decision and TX selection");
    tick();
    allow = 0;
    check(
        result_valid && duplicate_rx == retry_packet && delivery == !retry_packet &&
          seq == (retry_packet ? 2 : 1),
        "result, sequence and single delivery");
    if (retry_packet)
      check(acked_id == first_id(selected) && current_id == first_id(selected
            ) + 1 && !next_valid && current_prepared && !current_taken,
            "ACK promotes exact lookahead");
    retire = 1;
    tick();
    retire = 0;
  endtask

  initial begin
    tick();
    reset = 0;
    connection = binding(0);
    for (integer i = 0; i < 8; i++) begin
      if (i != 0) switch_to(i);
      check(!installed && seq == 0 && !next_valid, "fresh slot");
      if (i != 0) begin
        connection = binding(i - 1);
        install = 1;
        #1;
        check(install_accept == !DIRECTORY, "duplicate install policy");
        // Only the SW-guaranteed unique binding is sampled at the install edge.
        connection = binding(i);
      end
      install = 1;
      #1;
      check(install_accept, "unique install");
      tick();
      install = 0;
      candidate(first_id(i), 0);
      candidate(first_id(i) + 1, 1);
      packet(0);
    end
    for (integer i = 0; i < 8; i++) begin
      switch_to(i);
      check(installed && current_taken && current_id == first_id(i
            ) && next_prepared && next_id == first_id(i) + 1 && seq == 1,
            "restore RX/TX and sequence");
      check(
          rx_counter == (COUNTERS ? rx_seed + 1 : 0) && tx_counter == (COUNTERS ? tx_seed + 2 : 0),
          "restore both cursors");
      check(
          dut.tx.current_counter == tx_seed &&
            dut.tx.lookahead_counter == (COUNTERS ? tx_seed + 1 : 0),
          "restore slot counters");
      packet(1);
      check(rx_counter == (COUNTERS ? rx_seed + 1 : 0), "duplicate retains counter");
    end
    for (integer i = 0; i < 8; i++) begin
      switch_to(i);
      check(current_id == first_id(i) + 1 && !next_valid && seq == 2, "restore promoted head");
    end
    target  = 0;
    erase   = 1;
    request = 1;
    #1;
    check(!switch_ready && !accept, "history erase blocks switch");
    tick();
    erase = 0;
    tick();  // Save and read while drained, then revoke the grant before load.
    erase   = 1;
    request = 0;
    #1;
    check(!accept && !dut.tx.context_switch_accept, "scrub vetoes both owners in load");
    tick();
    check(selected == 7 && dut.tx.context_slot == 7 && seq == 2, "veto preserves active state");
    erase = 0;
    switch_to(0);
    reset = 1;
    tick();
    reset = 0;
    switch_to(6);
    check(!installed && !current_prepared && !next_valid && seq == 0, "reset masks old BRAM");
    install = 1;
    #1;
    check(install_accept, "reset clears duplicate directory");
    tick();
    done = 1;
  end
endmodule
