// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps

module tb_sec_kdf;
  reg clk = 0;
  always #6 clk = !clk;

  localparam [127:0] CCM_KEY = 128'h000102030405060708090a0b0c0d0e0f;
  localparam [127:0] CCM_BLOCK = 128'h00112233445566778899aabbccddeeff;
  localparam [127:0] CCM_RESULT = 128'h69c4e0d86a7b0430d8cdb78070b4c55a;

  reg rst = 1, start = 0, in_valid = 0, result_ready = 0, abort = 0, scrub_req = 0;
  reg [2:0] operation = 0;
  reg [7:0] length = 0, in_data = 0;
  reg [127:0] key = 0;
  wire ready, reject, in_ready, result_valid, scrub_done;
  wire [127:0] result, aes_key, aes_block, aes_result;
  wire aes_req, aes_grant, aes_result_valid;
  sle_sec_kdf dut (.*);

  // Model the owner's block arbitration with the real pinned AES8 datapath.
  // The CCM client takes priority between blocks. A granted block runs to completion.
  reg occupied = 0, owner_ccm = 0, ccm_req = 0;
  wire core_ready, core_result_valid;
  wire available = !rst && !occupied && core_ready;
  wire ccm_grant = available && ccm_req;
  assign aes_grant = available && !ccm_req && aes_req;
  wire ccm_selected = occupied ? owner_ccm : ccm_grant;
  wire ccm_result_valid = occupied && owner_ccm && core_result_valid;
  assign aes_result_valid = occupied && !owner_ccm && core_result_valid;
  int kdf_grants = 0, ccm_grants = 0, ccm_results = 0;

  sle_sec_aes8 aes (
      .clk(clk),
      .reset_n(!rst),
      .next(aes_grant || ccm_grant),
      .ready(core_ready),
      .key(ccm_selected ? CCM_KEY : aes_key),
      .block(ccm_selected ? CCM_BLOCK : aes_block),
      .result(aes_result),
      .result_valid(core_result_valid)
  );

  always @(posedge clk) begin
    if (rst) begin
      occupied  <= 0;
      owner_ccm <= 0;
    end else if (occupied && core_result_valid) begin
      occupied <= 0;
    end else if (aes_grant || ccm_grant) begin
      occupied  <= 1;
      owner_ccm <= ccm_grant;
    end
    if (aes_grant) kdf_grants <= kdf_grants + 1;
    if (ccm_grant) ccm_grants <= ccm_grants + 1;
    if (ccm_result_valid) begin
      if (aes_result !== CCM_RESULT) $fatal(1, "CCM AES block result differs");
      ccm_results <= ccm_results + 1;
    end
  end

  task automatic launch(input [2:0] op, input [7:0] count, input [127:0] input_key,
                        input [1023:0] message);
    while (!ready) @(negedge clk);
    operation = op;
    length = count;
    key = input_key;
    start = 1;
    @(negedge clk);
    start = 0;
    if (reject) $fatal(1, "rejected valid command op=%0d length=%0d", op, count);
    // The command must use the latched inputs, even while loading bytes.
    operation = 7;
    length = 0;
    key = 0;
    for (int i = 0; i < int'(count); i++) begin
      if (i % 7 == 1) @(negedge clk);
      if (!in_ready) $fatal(1, "input stream stalled at byte %0d of %0d", i, count);
      in_valid = 1;
      in_data  = message[1023-i*8-:8];
      @(negedge clk);
      in_valid = 0;
    end
    in_data = 0;
    if (in_ready) $fatal(1, "accepted input past end of message");
  endtask

  task automatic check_result(input string name, input [127:0] expected);
    while (!result_valid) @(negedge clk);
    repeat (3) begin
      if (result_valid !== 1'b1 || ready || result !== expected)
        $fatal(1, "%s expected=%032h actual=%032h", name, expected, result);
      @(negedge clk);
    end
    result_ready = 1;
    @(negedge clk);
    result_ready = 0;
    if (!ready || result_valid || result !== 0) $fatal(1, "result handshake: %s", name);
  endtask

  task automatic preempt(input int initial_grants);
    reg [255:0] pending;
    // Request CCM during the first CMAC data block. Keep it requested for
    // two grants so the second CCM block wins against a pending KDF block.
    while (kdf_grants != initial_grants + 2) @(negedge clk);
    ccm_req = 1;
    while (!aes_req) @(negedge clk);
    pending = {aes_key, aes_block};
    while (ccm_grants != 2) begin
      if (!aes_req || aes_grant || {aes_key, aes_block} !== pending)
        $fatal(1, "KDF request changed while waiting for CCM");
      @(negedge clk);
    end
    ccm_req = 0;
    while (ccm_results != 2) begin
      if (!aes_req || aes_grant || {aes_key, aes_block} !== pending || aes_result_valid)
        $fatal(1, "KDF advanced during second CCM block");
      @(negedge clk);
    end
    if (!aes_grant || {aes_key, aes_block} !== pending) $fatal(1, "KDF did not resume after CCM");
  endtask

  task automatic check_erased;
    if (!scrub_done || ready || aes_req || in_ready || result_valid || result !== 0)
      $fatal(1, "scrub acknowledgement exposes an active command");
    if ({dut.cmac.key_hold, dut.cmac.subkey, dut.cmac.chain, dut.cmac.block_hold,
         dut.cmac.ram_data} !== 0)
      $fatal(1, "secret register was not erased");
    for (int i = 0; i < 128; i++)
      if (dut.cmac.message_ram[i] !== 0) $fatal(1, "message RAM[%0d] was not erased", i);
  endtask

  task automatic reject_command(input [2:0] op, input [7:0] count);
    int before_grants;
    before_grants = kdf_grants;
    operation = op;
    length = count;
    start = 1;
    @(negedge clk);
    start = 0;
    if (!reject || !ready || in_ready || aes_req) $fatal(1, "invalid command accepted");
    @(negedge clk);
    if (reject || result_valid || kdf_grants != before_grants) $fatal(1, "invalid command ran");
  endtask

  int vectors_file, vector_count = 0, initial_grants, block_count;
  string name;
  reg [2:0] op;
  reg [7:0] count;
  reg [127:0] input_key, expected;
  reg [1023:0] message;
  reg [ 255:0] in_flight_data;

  initial begin
    // The shared AES8 owner holds reset for the adapter's 180 + 16 clocks.
    repeat (196) @(negedge clk);
    rst = 0;
    while (!scrub_done) @(negedge clk);
    check_erased();
    @(negedge clk);

    vectors_file = $fopen("vectors.txt", "r");
    if (!vectors_file) $fatal(1, "missing vectors.txt");
    while ($fscanf(
        vectors_file, "%s %h %h %h %h %h", name, op, count, input_key, message, expected
    ) == 6) begin
      initial_grants = kdf_grants;
      launch(op, count, input_key, message);
      if (name == "rfc4493_64") preempt(initial_grants);
      check_result(name, expected);
      block_count = (op == 2 || op == 5) ? 1 : 1 + (count == 0 ? 1 : (int'(count) + 15) / 16);
      if (kdf_grants - initial_grants != block_count) $fatal(1, "unexpected AES count: %s", name);
      vector_count++;
    end
    if (!$feof(vectors_file) || vector_count != 271) $fatal(1, "incomplete vector set");
    $fclose(vectors_file);
    $display("PASS %0d bit-exact vectors and CCM block priority", vector_count);

    reject_command(0, 129);
    reject_command(2, 15);
    reject_command(3, 17);
    reject_command(6, 16);

    launch(1, 128, CCM_KEY, {128{8'ha5}});
    while (!result_valid) @(negedge clk);
    if (dut.cmac.key_hold == 0 || dut.cmac.subkey == 0 || dut.cmac.chain == 0 ||
        dut.cmac.block_hold == 0 || dut.cmac.ram_data == 0)
      $fatal(1, "scrub fixture is empty");
    scrub_req = 1;
    while (!scrub_done) @(negedge clk);
    check_erased();
    repeat (2) @(negedge clk);
    if (!scrub_done) $fatal(1, "scrub_done dropped while requested");
    scrub_req = 0;
    @(negedge clk);

    initial_grants = kdf_grants;
    launch(0, 32, CCM_KEY, {32{32'hcafebabe}});
    while (kdf_grants != initial_grants + 3) @(negedge clk);
    in_flight_data = {aes_key, aes_block};
    abort = 1;
    @(negedge clk);
    abort = 0;
    while (!aes_result_valid) begin
      if (aes_req || ready || result_valid || scrub_done || {aes_key, aes_block} !== in_flight_data)
        $fatal(1, "abort changed the in-flight AES request");
      @(negedge clk);
    end
    while (!scrub_done) begin
      if (result_valid) $fatal(1, "aborted command published a result");
      @(negedge clk);
    end
    check_erased();
    @(negedge clk);
    launch(2, 16, CCM_KEY, {CCM_BLOCK, 896'b0});
    check_result("ECB after cancellation", CCM_RESULT);
    $display("PASS command rejection, startup/scrub/abort zeroization and reuse");
    $finish;
  end

  initial #10000000 $fatal(1, "KDF timeout");
endmodule
