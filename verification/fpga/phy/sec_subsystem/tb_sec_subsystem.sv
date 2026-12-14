// SPDX-License-Identifier: AGPL-3.0-only
module tb_sec_subsystem #(
    parameter TWO_PEERS = 0
);
  localparam [15:0] SEC_ABI = 'h0400, SEC_CAPS = 'h0404, SEC_CMD = 'h0408,
      SEC_STATUS = 'h040c, SEC_SLOT = 'h0410, SEC_HANDLE_LO = 'h0414,
      SEC_HANDLE_HI = 'h0418, SEC_OP = 'h041c, SEC_TAG = 'h0420, SEC_ACK = 'h0424,
      SEC_RESULT_HANDLE_LO = 'h0428, SEC_RESULT_HANDLE_HI = 'h042c, SEC_LENGTH = 'h0430,
      SEC_RESULT_LENGTH = 'h0434, SEC_PUBLIC_IN = 'h0440, SEC_PUBLIC_OUT = 'h04c0,
      SEC_DHKEY_IN = 'h0500, SEC_PAIR_NONCE_IN = 'h0520, SEC_PAIR_EXPECTED_IN = 'h0530;
  localparam [31:0] LOAD_DHKEY = 1, CONFIRM = 2, CHECK = 3, DERIVE_LTK = 4,
      DERIVE_SK = 5, REVOKE = 6, SCRUB_ALL = 7, KEYGEN = 'h10, ECDH = 'h11;
  localparam [7:0] OK = 0, BAD_PARAM = 1, DISABLED = 2, BAD_BINDING = 3, BAD_STATE = 4, MISMATCH = 5, INVALID_POINT = 6, ENGINE_ERROR = 7, REVOKED = 8;
  localparam VAULT_WORDS = 128;
  localparam [1:0] AXI_OK = 0, AXI_SLVERR = 2;

  reg clk = 0;
  always #6 clk = !clk;
  reg resetn = 0;
  reg [15:0] s_axi_awaddr = 0, s_axi_araddr = 0;
  reg s_axi_awvalid = 0, s_axi_wvalid = 0, s_axi_bready = 0;
  reg s_axi_arvalid = 0, s_axi_rready = 0;
  reg [31:0] s_axi_wdata = 0;
  reg [ 3:0] s_axi_wstrb = 4'hf;
  wire s_axi_awready, s_axi_wready, s_axi_bvalid, s_axi_arready, s_axi_rvalid;
  wire [1:0] s_axi_bresp, s_axi_rresp;
  wire [ 31:0] s_axi_rdata;

  reg  [  7:0] slot_bound = '1;
  reg  [511:0] slot_binding;
  reg  [ 15:0] slot_sk_mode = 0;
  wire [  7:0] slot_local_first = TWO_PEERS ? 8'h01 : 8'hff;
  wire [  7:0] slot_revoking;
  wire [  7:0] admission_fence;
  reg commit_ready = 0, stop_req = 0;
  wire command_done, commit_valid, stop_done, revoke_valid, revoke_all;
  wire [2:0] commit_slot, revoke_slot;
  wire [127:0] commit_key;
  wire [63:0] commit_iv, commit_handle, commit_binding;
  wire entropy_ready;
  reg entropy_error = 0;
  wire entropy_valid = entropy_ready && !entropy_error;
  wire [255:0] entropy_word = 256'h000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f;

  reg ccm_reserve = 0, ccm_aes_req = 0;
  reg [127:0] ccm_aes_key = 0, ccm_aes_block = 0;
  wire ccm_aes_grant, ccm_aes_result_valid, aes_reset_n, aes_next, aes_ready, aes_result_valid;
  wire [127:0] ccm_aes_result, aes_key, aes_block, aes_result;
  wire ccm_aes_clear = 0;
  wire ccm_aes_cleared, ccm_aes_idle;
  sle_sec_subsystem dut (.*);
  sle_sec_aes8 aes (
      .clk(clk),
      .reset_n(aes_reset_n),
      .next(aes_next),
      .ready(aes_ready),
      .key(aes_key),
      .block(aes_block),
      .result(aes_result),
      .result_valid(aes_result_valid)
  );

  // Return the data-plane certificates separately, with clear deliberately last.
  int revoke_age = 0, retire_count = 0, aes_hold = 0;
  reg  revoke_all_q = 0;
  wire same_scope = revoke_valid && revoke_all == revoke_all_q;
  wire drain_done = same_scope && revoke_age == 5;
  wire clear_done = same_scope && revoke_age == (revoke_all ? 600 : 400);
  always @(posedge clk) begin
    revoke_all_q <= revoke_all;
    revoke_age   <= same_scope ? revoke_age + 1 : 0;
    if (clear_done) retire_count <= retire_count + 1;
    if (resetn && !aes_reset_n) aes_hold <= aes_hold + 1;
    else if (aes_hold != 0) begin
      if (aes_hold < 196) $fatal(1, "AES scrub held for only %0d clocks", aes_hold);
      aes_hold <= 0;
    end
    if (revoke_valid && slot_revoking !== ((revoke_all || dut.new_stop) ? 8'hff : 8'b1 << revoke_slot))
      $fatal(1, "unexpected revoke fence %02h", slot_revoking);
    if (resetn && revoke_valid && revoke_all && admission_fence !== 8'hff)
      $fatal(1, "global revoke left ingress open");
    if (resetn && !commit_valid && {commit_key, commit_iv} !== 192'b0)
      $fatal(1, "private commit bus exposed data without valid");
  end

  reg [255:0] dhkey[8];
  reg [351:0] ltk_context[8];
  reg [127:0] mackey[8], ltk[8], rb[8], confirm_tag[8], g_tag[8], t_tag[8], sk[8];
  reg [1023:0] pair_public_keys[8];
  reg [423:0] g_check[8], t_check[8];
  reg [223:0] sk_inputs[8];
  reg [63:0] iv[8], handles[8];
  reg [127:0] ccm_key[2], ccm_block[2], ccm_result[2];
  reg [31:0] tag = 0;

  task automatic read_pairing(input integer fd, input int slot);
    if ($fscanf(
            fd,
            "%h %h %h %h %h %h %h %h %h %h %h %h %h %h",
            dhkey[slot],
            ltk_context[slot],
            mackey[slot],
            ltk[slot],
            pair_public_keys[slot],
            rb[slot],
            confirm_tag[slot],
            g_check[slot],
            g_tag[slot],
            t_check[slot],
            t_tag[slot],
            sk_inputs[slot],
            sk[slot],
            iv[slot]
        ) != 14)
      $fatal(1, "invalid pairing fixture for slot %0d", slot);
  endtask

  // Packed values carry the first message byte at their MSB. AXI word byte 0 is at the LSB.
  function automatic [31:0] axi_word(input [1023:0] bytes, input int length, input int offset);
    axi_word = 0;
    for (int i = 0; i < 4; i++)
    if (offset + i < length) axi_word[8*i+:8] = bytes[8*(length-1-offset-i)+:8];
  endfunction

  task automatic axi_write(input [15:0] addr, input [31:0] data, input [1:0] response = AXI_OK);
    @(negedge clk);
    s_axi_awaddr  = addr;
    s_axi_wdata   = data;
    s_axi_awvalid = 1;
    s_axi_wvalid  = 1;
    fork
      begin
        do @(posedge clk); while (!s_axi_awready);
        @(negedge clk);
        s_axi_awvalid = 0;
      end
      begin
        do @(posedge clk); while (!s_axi_wready);
        @(negedge clk);
        s_axi_wvalid = 0;
        s_axi_wdata  = 0;
      end
    join
    s_axi_bready = 1;
    do @(posedge clk); while (!s_axi_bvalid);
    if (s_axi_bresp !== response)
      $fatal(1, "write %04h: BRESP %b expected %b", addr, s_axi_bresp, response);
    @(negedge clk);
    s_axi_bready = 0;
  endtask

  task automatic axi_read(input [15:0] addr, output [31:0] data, input [1:0] response = AXI_OK);
    @(negedge clk);
    s_axi_araddr  = addr;
    s_axi_arvalid = 1;
    do @(posedge clk); while (!s_axi_arready);
    @(negedge clk);
    s_axi_arvalid = 0;
    s_axi_rready  = 1;
    do @(posedge clk); while (!s_axi_rvalid);
    if (s_axi_rresp !== response)
      $fatal(1, "read %04h: RRESP %b expected %b", addr, s_axi_rresp, response);
    data = s_axi_rdata;
    @(negedge clk);
    s_axi_rready = 0;
  endtask

  task automatic expect_read(input [15:0] addr, input [31:0] expected_data,
                             input [1:0] response = AXI_OK);
    reg [31:0] value;
    axi_read(addr, value, response);
    if (value !== expected_data)
      $fatal(1, "read %04h: data %08h expected %08h", addr, value, expected_data);
  endtask

  task automatic write_bytes(input [15:0] address, input int length, input [1023:0] bytes);
    for (int i = 0; i < length; i += 4) axi_write(address + 16'(i), axi_word(bytes, length, i));
  endtask

  task automatic expect_public(input int length, input [511:0] bytes = 0);
    expect_read(SEC_RESULT_LENGTH, 32'(length));
    for (int i = 0; i < 64; i += 4)
      expect_read(SEC_PUBLIC_OUT + 16'(i), axi_word(bytes, length, i));
  endtask

  task automatic submit(input int slot, input [63:0] handle, input [31:0] op, input int length,
                        input [31:0] command);
    tag++;
    axi_write(SEC_SLOT, 32'(slot));
    axi_write(SEC_HANDLE_LO, handle[31:0]);
    axi_write(SEC_HANDLE_HI, handle[63:32]);
    axi_write(SEC_OP, op);
    axi_write(SEC_LENGTH, 32'(length));
    axi_write(SEC_TAG, tag);
    axi_write(SEC_CMD, command);
    expect_read(SEC_ACK, 0);
    if (dut.public_result !== 0) $fatal(1, "stale public result at command start");
  endtask

  task automatic finish_command(input [7:0] code);
    reg [31:0] status;
    do axi_read(SEC_STATUS, status); while (status[0] === 1'b1);
    if (status[1:0] !== 2'b10 || status[15:8] !== code || status[3] !== 1'b0)
      $fatal(1, "tag %0d: status %08h expected DONE, code %02h", tag, status, code);
    expect_read(SEC_ACK, tag);
    for (int i = 0; i < 48; i++)
      if (dut.staging_words[i] !== 0) $fatal(1, "tag %0d: staging word %0d survived", tag, i);
  endtask

  task automatic expect_vault(input int slot, input int word_index, input int length,
                              input [1023:0] bytes = 0);
    for (int i = 0; i < length; i += 4)
      if (dut.vault.secret_words[slot*VAULT_WORDS+word_index+i/4] !== axi_word(bytes, length, i))
        $fatal(1, "slot %0d vault word %0d: unexpected content", slot, word_index + i / 4);
  endtask

  task automatic expect_scrubbed_slot(input int slot);
    expect_vault(slot, 0, 128);
    for (int index = 32; index < VAULT_WORDS; index += 32) expect_vault(slot, index, 128);
    if ({dut.vault.handle_id[slot], dut.vault.allocated[slot], dut.vault.has_dhkey[slot],
         dut.vault.has_ltk[slot], dut.vault.has_verified_peer[slot],
         dut.vault.has_sk[slot]} !== 69'b0)
      $fatal(1, "slot %0d remained allocated after scrub", slot);
  endtask

  reg [127:0] committed_sk[0:7];

  task automatic expect_active_slot(input int slot);
    expect_vault(slot, 0, 32);
    expect_vault(slot, 8, 32, {mackey[slot], ltk[slot]});
    expect_vault(slot, 16, 24);
    expect_vault(slot, 32, 44, ltk_context[slot]);
    if (dut.vault.handle_id[slot] !== handles[slot] ||
        {dut.vault.has_dhkey[slot], dut.vault.has_ltk[slot], dut.vault.has_verified_peer[slot],
         dut.vault.has_sk[slot]} !== 4'b0111)
      $fatal(1, "slot %0d active metadata changed", slot);
  endtask

  task automatic establish_key(input int slot);
    reg [31:0] low, high, word_data;
    reg [511:0] public_key;
    int fd;
    submit(slot, 0, 0, 0, KEYGEN);
    finish_command(OK);
    axi_read(SEC_RESULT_HANDLE_LO, low);
    axi_read(SEC_RESULT_HANDLE_HI, high);
    if ({high, low} == 0 || {high, low} === handles[slot])
      $fatal(1, "slot %0d received invalid or reused handle", slot);
    handles[slot] = {high, low};
    for (int i = 0; i < 64; i += 4) begin
      axi_read(SEC_PUBLIC_OUT + 16'(i), word_data);
      public_key[511-8*i-:32] = {
        word_data[7:0], word_data[15:8], word_data[23:16], word_data[31:24]
      };
    end
    fd = $fopen($sformatf("pairing-%0d.txt", slot), "r");
    do read_pairing(fd, slot); while (pair_public_keys[slot][1023:512] !== public_key);
    $fclose(fd);
    write_bytes(SEC_PUBLIC_IN, 64, pair_public_keys[slot][511:0]);
    submit(slot, handles[slot], 0, 64, ECDH);
    finish_command(OK);
    expect_vault(slot, 0, 32, dhkey[slot]);
  endtask

  // preempt_running waits for a KDF block to start before asserting the CCM request.
  // Otherwise KDF is waiting for its first AES block behind a CCM reservation.
  task automatic run_ccm(input int vector, input bit preempt_running);
    if (preempt_running) begin
      while (!dut.kdf_grant) @(negedge clk);
      @(negedge clk);
      if (aes_ready !== 1'b0) $fatal(1, "CCM injection missed in-flight KDF block");
    end else begin
      while (!dut.kdf_req) @(negedge clk);
      repeat (3) begin
        @(posedge clk);
        if (aes_ready !== 1'b1 || aes_next !== 1'b0 || dut.kdf_grant !== 1'b0)
          $fatal(1, "CCM reservation did not hold back KDF");
      end
      @(negedge clk);
    end
    ccm_reserve   = 0;
    ccm_aes_key   = ccm_key[vector];
    ccm_aes_block = ccm_block[vector];
    ccm_aes_req   = 1;
    @(posedge clk);
    while (!aes_ready) begin
      if (ccm_aes_grant !== 1'b0 || aes_next !== 1'b0) $fatal(1, "overlapped a running AES block");
      @(posedge clk);
    end
    if (ccm_aes_grant !== 1'b1 || dut.kdf_grant !== 1'b0 || aes_next !== 1'b1 ||
        (preempt_running ? !dut.kdf_aes_result_valid : !dut.kdf_req))
      $fatal(1, "CCM missed the first available AES boundary");
    @(negedge clk);
    ccm_aes_req = 0;
    do @(posedge clk); while (!ccm_aes_result_valid);
    if (ccm_aes_result !== ccm_result[vector] || dut.kdf_aes_result_valid !== 1'b0)
      $fatal(1, "CCM block %0d differs from independent AES oracle or was misrouted", vector);
    if (!preempt_running && dut.kdf_grant !== 1'b1)
      $fatal(1, "pending KDF did not launch at the CCM block boundary");
    @(negedge clk);
    if (ccm_aes_result_valid !== 1'b0 || ccm_aes_result !== 0)
      $fatal(1, "stale CCM result after ownership changed");
  endtask

  task automatic derive_ltk(input int slot, input bit preempt = 0);
    write_bytes(SEC_PUBLIC_IN, 44, ltk_context[slot]);
    submit(slot, handles[slot], 0, 44, DERIVE_LTK);
    if (preempt) run_ccm(0, 1);
    finish_command(OK);
    expect_public(0);
    expect_vault(slot, 0, 32);
    expect_vault(slot, 8, 32, {mackey[slot], ltk[slot]});
    expect_vault(slot, 32, 44, ltk_context[slot]);
  endtask

  task automatic generate_pair_confirmation(input int slot);
    write_bytes(SEC_PUBLIC_IN, 128, pair_public_keys[slot]);
    write_bytes(SEC_PAIR_NONCE_IN, 16, rb[slot]);
    write_bytes(SEC_PAIR_EXPECTED_IN, 16, confirm_tag[slot]);
    submit(slot, handles[slot], 0, 160, CHECK);
    finish_command(OK);
    expect_public(0);
    write_bytes(SEC_PUBLIC_IN, 128, pair_public_keys[slot]);
    write_bytes(SEC_PAIR_NONCE_IN, 16, rb[slot]);
    submit(slot, handles[slot], 0, 144, CONFIRM);
    finish_command(OK);
    expect_public(16, confirm_tag[slot]);
  endtask

  task automatic generate_peer_authenticator(input int slot);
    write_bytes(SEC_PUBLIC_IN, 53, g_check[slot]);
    submit(slot, handles[slot], 1, 53, CONFIRM);
    finish_command(OK);
    expect_public(16, g_tag[slot]);
  endtask

  task automatic check_peer_authenticator(input int slot, input bit good);
    int prior_retires;
    prior_retires = retire_count;
    write_bytes(SEC_PUBLIC_IN, 69, {t_check[slot], (t_tag[slot] ^ (good ? 128'b0 : 128'b1))});
    submit(slot, handles[slot], 1, 69, CHECK);
    finish_command(good ? OK : MISMATCH);
    expect_public(0);
    if (retire_count != prior_retires + int'(!good))
      $fatal(1, "slot %0d CHECK result did not match the revoke handshake", slot);
    if (!good) expect_scrubbed_slot(slot);
  endtask

  task automatic derive_sk(input int slot, input [7:0] code = OK, input bit preempt = 0);
    int mode;
    mode = int'(slot_sk_mode[slot*2+:2]);
    write_bytes(SEC_PUBLIC_IN, 28, sk_inputs[slot]);
    ccm_reserve = preempt;
    submit(slot, handles[slot], mode == 1 ? 32'd0 : 32'(mode), 28, DERIVE_SK);
    if (preempt) run_ccm(1, 0);
    if (code == OK) begin
      while (!commit_valid) @(negedge clk);
      repeat (3) begin
        if (commit_valid !== 1'b1 || commit_slot !== 3'(slot) || commit_key !== sk[slot] ||
            commit_iv !== iv[slot] || commit_handle !== handles[slot] ||
            commit_binding !== slot_binding[slot*64+:64])
          $fatal(1, "slot %0d mode %0d: commit record differs from oracle", slot, mode);
        @(negedge clk);
      end
      expect_read(SEC_ACK, 0);
      expect_public(0);
      commit_ready = 1;
      @(posedge clk);
      committed_sk[slot] = commit_key;
      @(negedge clk);
      commit_ready = 0;
    end
    finish_command(code);
    expect_public(0);
    if (commit_valid !== 1'b0) $fatal(1, "commit remained asserted after completion");
    if (code == OK) expect_active_slot(slot);
  endtask

  task automatic check_private_windows;
    for (int i = 0; i < 128; i += 4) expect_read(SEC_PUBLIC_IN + 16'(i), 0);
    for (int i = 0; i < 32; i += 4) begin
      expect_read(SEC_DHKEY_IN + 16'(i), 0, AXI_SLVERR);
      axi_write(SEC_DHKEY_IN + 16'(i), '1, AXI_SLVERR);
      expect_read(SEC_PAIR_NONCE_IN + 16'(i), 0);
    end
  endtask

  task automatic phase_two;
    int fd;
    reg [31:0] lo, hi, word_data;
    reg [255:0] priv[2];
    reg [511:0] expected_pub[2], exchanged_pub[2];
    reg [127:0] exchanged_auth[2];
    fd = $fopen("p256.txt", "r");
    for (int slot = 0; slot < 2; slot++)
      if ($fscanf(fd, "%h %h", priv[slot], expected_pub[slot]) != 2)
        $fatal(1, "invalid P-256 fixture for slot %0d", slot);
    read_pairing(fd, 0);
    if ($rewind(fd) != 0) $fatal(1, "cannot rewind P-256 fixtures");
    for (int slot = 0; slot < 2; slot++)
      if ($fscanf(fd, "%h %h", priv[slot], expected_pub[slot]) != 2)
        $fatal(1, "invalid P-256 fixture for slot %0d", slot);
    read_pairing(fd, 1);
    $fclose(fd);
    expect_read(SEC_CAPS, 5);
    check_private_windows();

    for (int slot = 0; slot < 2; slot++) begin
      if (slot == 0) ccm_reserve = 1;
      submit(slot, 0, 0, 0, KEYGEN);
      if (slot == 0) begin
        while (!dut.drbg_req) @(negedge clk);
        repeat (3) begin
          @(negedge clk);
          if (aes_next || !aes_ready) $fatal(1, "DRBG bypassed the CCM reservation");
        end
        ccm_aes_key   = ccm_key[0];
        ccm_aes_block = ccm_block[0];
        ccm_aes_req   = 1;
        @(posedge clk);
        if (!ccm_aes_grant || dut.drbg_grant) $fatal(1, "DRBG bypassed CCM priority");
        @(negedge clk);
        ccm_aes_req = 0;
        ccm_reserve = 0;
        do @(posedge clk); while (!ccm_aes_result_valid);
        if (ccm_aes_result !== ccm_result[0] || !dut.drbg_grant)
          $fatal(1, "CCM/DRBG block result or handoff mismatch");
        @(negedge clk);
      end
      finish_command(OK);
      axi_read(SEC_RESULT_HANDLE_LO, lo);
      axi_read(SEC_RESULT_HANDLE_HI, hi);
      handles[slot] = {hi, lo};
      if (handles[slot] == 0 || (slot == 1 && handles[slot] == handles[0]))
        $fatal(1, "slot %0d: invalid KEYGEN handle", slot);
      expect_public(64, expected_pub[slot]);
      for (int i = 0; i < 64; i += 4) begin
        axi_read(SEC_PUBLIC_OUT + 16'(i), word_data);
        exchanged_pub[slot][511-8*i-:32] = {
          word_data[7:0], word_data[15:8], word_data[23:16], word_data[31:24]
        };
      end
      expect_vault(slot, 22, 32, priv[slot]);
      expect_vault(slot, 0, 32);
      check_private_windows();
    end

    write_bytes(SEC_PUBLIC_IN, 64, 0);
    submit(0, handles[0], 0, 64, ECDH);
    finish_command(INVALID_POINT);
    expect_public(0);
    expect_vault(0, 22, 32, priv[0]);
    expect_vault(0, 0, 32);
    if (dut.vault.handle_id[0] !== handles[0]) $fatal(1, "invalid peer consumed the slot");

    for (int slot = 0; slot < 2; slot++) begin
      write_bytes(SEC_PUBLIC_IN, 64, exchanged_pub[1-slot]);
      submit(slot, handles[slot], 0, 64, ECDH);
      finish_command(OK);
      expect_public(0);
      expect_vault(slot, 0, 32, dhkey[slot]);
      expect_vault(slot, 22, 32);
      check_private_windows();
      if (slot == 0) begin
        write_bytes(SEC_PUBLIC_IN, 128, pair_public_keys[slot] ^ 1024'd1);
        write_bytes(SEC_PAIR_NONCE_IN, 16, rb[slot]);
        submit(slot, handles[slot], 0, 144, CONFIRM);
        finish_command(BAD_PARAM);
        expect_public(0);
        expect_vault(slot, 0, 32, dhkey[slot]);
      end
      generate_pair_confirmation(slot);
      derive_ltk(slot);
      write_bytes(SEC_PUBLIC_IN, 53, slot == 0 ? g_check[slot] : t_check[slot]);
      submit(slot, handles[slot], 1, 53, CONFIRM);
      finish_command(OK);
      expect_public(16, slot == 0 ? g_tag[slot] : t_tag[slot]);
      for (int i = 0; i < 16; i += 4) begin
        axi_read(SEC_PUBLIC_OUT + 16'(i), word_data);
        exchanged_auth[slot][127-8*i-:32] = {
          word_data[7:0], word_data[15:8], word_data[23:16], word_data[31:24]
        };
      end
    end
    for (int slot = 0; slot < 2; slot++) begin
      write_bytes(SEC_PUBLIC_IN, 69, {
                  (slot == 0 ? t_check[slot] : g_check[slot]), exchanged_auth[1-slot]});
      submit(slot, handles[slot], 1, 69, CHECK);
      finish_command(OK);
      expect_public(0);
      derive_sk(slot);
      check_private_windows();
    end
    if (committed_sk[0] !== committed_sk[1]) $fatal(1, "peers derived different session keys");
    $display(
        "PASS: P-256 KEYGEN, invalid point isolation, bidirectional ECDH and identical oracle SK");
    submit(0, handles[0], 0, 0, REVOKE);
    finish_command(OK);
    expect_scrubbed_slot(0);
    expect_active_slot(1);
    entropy_error = 1;
    submit(2, 0, 0, 0, KEYGEN);
    finish_command(ENGINE_ERROR);
    expect_public(0);
    expect_scrubbed_slot(2);
    expect_active_slot(1);
    entropy_error = 0;
    submit(0, 0, 0, 0, SCRUB_ALL);
    finish_command(OK);
    for (int slot = 0; slot < 8; slot++) expect_scrubbed_slot(slot);
    $display("PASS: P-256 single-slot and global scrub, entropy health failure");
    slot_binding[2*64+:64]++;
    submit(2, 0, 0, 0, KEYGEN);
    wait (dut.state == dut.ECDH_WAIT);
    @(negedge clk);
    stop_req = 1;
    wait (stop_done);
    finish_command(REVOKED);
    expect_public(0);
    expect_scrubbed_slot(2);
    if ({dut.private_scalar, dut.ecdh_shared, dut.drbg_result} !== 0)
      $fatal(1, "STOP left asymmetric engine material");
    stop_req = 0;
    $display("PASS: STOP aborts in-flight P-256 and completes after secret scrub");
    slot_binding[2*64+:64]++;
    entropy_error = 1;
    submit(2, 0, 0, 0, KEYGEN);
    wait (dut.revoking && !dut.global_clear && dut.drbg_cleared);
    @(negedge clk);
    stop_req = 1;
    wait (stop_done);
    finish_command(REVOKED);
    expect_scrubbed_slot(2);
    $display("PASS: STOP broadens a slot revoke while the DRBG scrub hold is active");
  endtask

  initial begin : scenarios
    int fd, prior_retires;
    reg [31:0] status;
    fd = $fopen("ccm.txt", "r");
    for (int i = 0; i < 2; i++)
    if ($fscanf(fd, "%h %h %h", ccm_key[i], ccm_block[i], ccm_result[i]) != 3)
      $fatal(1, "invalid CCM fixture %0d", i);
    $fclose(fd);

    for (int slot = 0; slot < 8; slot++) begin
      slot_binding[slot*64+:64] = 64'h20e2b00000a10010 + (64'(slot) << 8);
      handles[slot] = 0;
    end
    slot_sk_mode[7*2+:2] = 2;
    slot_sk_mode[3*2+:2] = 1;
    repeat (4) @(negedge clk);
    resetn = 1;
    do axi_read(SEC_STATUS, status); while (status[0] === 1'b1);
    if (status !== 32'h4 || retire_count != 1) $fatal(1, "reset scrub did not reach QUIET");
    for (int slot = 0; slot < 8; slot++) expect_scrubbed_slot(slot);
    expect_read(SEC_ABI, 32'h00010000);
    check_private_windows();
    submit(0, 0, 0, 32, LOAD_DHKEY);
    finish_command(DISABLED);
    expect_scrubbed_slot(0);
    // A dirty staging word keeps the rejected command busy through cleanup.
    axi_write(SEC_PUBLIC_IN, 1);
    submit(0, 0, 0, 0, 0);
    axi_write(SEC_TAG, ~tag, AXI_SLVERR);
    expect_read(SEC_TAG, tag);
    finish_command(BAD_PARAM);
    axi_write(SEC_TAG, 0);
    expect_read(SEC_ACK, tag);
    axi_write(SEC_CMD, LOAD_DHKEY);
    tag = 0;
    finish_command(BAD_PARAM);
    $display("PASS: busy TAG rejection, durable ACK and zero tag rejection");
    if (TWO_PEERS) begin
      phase_two();
      $finish(0);
    end
    expect_read(SEC_CAPS, 5);

    establish_key(0);
    generate_pair_confirmation(0);
    derive_ltk(0, 1);
    generate_peer_authenticator(0);
    derive_sk(0, BAD_STATE);  // Pair confirmation alone cannot authorize session commit.
    check_peer_authenticator(0, 1);
    derive_sk(0);
    $display("PASS: slot 0 pairing, reversed CMAC, CCM alongside DERIVE_LTK");

    establish_key(7);
    derive_ltk(7);
    generate_peer_authenticator(7);
    check_peer_authenticator(7, 1);
    generate_peer_authenticator(7);  // DERIVE_SK must clear the preceding public result.
    derive_sk(7, OK, 1);
    $display("PASS: slot 7 pairing, ECB, CCM reservation and priority during DERIVE_SK");

    establish_key(3);
    derive_ltk(3);
    generate_peer_authenticator(3);
    check_peer_authenticator(3, 1);
    derive_sk(3);
    expect_active_slot(0);
    expect_active_slot(7);
    prior_retires = retire_count;
    submit(3, handles[3], 0, 0, REVOKE);
    finish_command(OK);
    if (retire_count != prior_retires + 1) $fatal(1, "REVOKE finished before data-plane clear");
    expect_scrubbed_slot(3);
    derive_sk(3, BAD_BINDING);
    expect_active_slot(0);
    expect_active_slot(7);
    $display("PASS: slot 3 pairing, raw CMAC, single-slot revoke and isolation");

    slot_binding[3*64+:64]++;
    establish_key(3);
    derive_ltk(3);
    generate_peer_authenticator(3);
    check_peer_authenticator(3, 0);
    derive_sk(3, BAD_BINDING);
    expect_active_slot(0);
    expect_active_slot(7);
    $display("PASS: failed CHECK revokes and zeroizes only its own slot");

    slot_binding[3*64+:64]++;
    establish_key(3);
    derive_ltk(3);
    check_peer_authenticator(3, 1);
    write_bytes(SEC_PUBLIC_IN, 28, sk_inputs[3]);
    submit(3, handles[3], 0, 28, DERIVE_SK);
    while (!commit_valid) @(negedge clk);
    prior_retires = retire_count;
    slot_binding[3*64+63] = ~slot_binding[3*64+63];
    commit_ready = 1;
    #1;
    if (commit_valid !== 0 || slot_revoking[3] !== 1 ||
        {commit_key, commit_iv, commit_handle, commit_binding} !== 0)
      $fatal(1, "binding change did not fence a stalled commit immediately");
    @(negedge clk);
    slot_binding[3*64+63] = ~slot_binding[3*64+63];
    commit_ready = 0;
    finish_command(REVOKED);
    expect_scrubbed_slot(3);
    if (retire_count != prior_retires + 1) $fatal(1, "restored binding canceled the revoke");
    submit(3, 0, 0, 0, KEYGEN);
    finish_command(BAD_STATE);
    expect_active_slot(0);
    expect_active_slot(7);
    $display("PASS: changed binding fences a stalled commit, scrubs, and preserves its tombstone");

    // Populate all eight slots before checking the full physical scrub.
    slot_binding[3*64+:64]++;
    for (int slot = 1; slot < 7; slot++) establish_key(slot);
    prior_retires = retire_count;
    submit(0, 0, 0, 0, SCRUB_ALL);
    finish_command(OK);
    if (retire_count != prior_retires + 1) $fatal(1, "SCRUB_ALL ended before data-plane clear");
    expect_read(SEC_STATUS, 32'h6);
    expect_public(0);
    for (int slot = 0; slot < 8; slot++) expect_scrubbed_slot(slot);
    derive_sk(7, BAD_BINDING);
    $display("PASS: SCRUB_ALL zeroizes all 1024 BRAM words and invalidates stale handles");

    slot_binding[0+:64]++;
    establish_key(0);
    write_bytes(SEC_PUBLIC_IN, 44, ltk_context[0]);
    submit(0, handles[0], 0, 44, DERIVE_LTK);
    while (!dut.kdf_grant) @(negedge clk);
    @(negedge clk);
    prior_retires = retire_count;
    stop_req = 1;
    while (!stop_done) @(negedge clk);
    if (retire_count != prior_retires + 1) $fatal(1, "STOP ended before data-plane clear");
    for (int slot = 0; slot < 8; slot++) expect_scrubbed_slot(slot);
    finish_command(REVOKED);
    expect_read(SEC_STATUS, 32'h00000806);
    expect_public(0);
    stop_req = 0;
    $display("PASS: STOP drains a running KDF block and completes after global scrub");
    $display("PASS: SEC subsystem standalone regression");
    $finish(0);
  end

  initial begin
    repeat (TWO_PEERS ? 12000000 : 60000000) @(negedge clk);
    $fatal(1, "timeout: tag=%0d state=%0d ack=%0d slot=%0d", tag, dut.state, dut.ack, dut.job_slot);
  end
endmodule
