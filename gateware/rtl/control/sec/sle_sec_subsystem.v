// SPDX-License-Identifier: AGPL-3.0-only
// Standalone SEC AXI-Lite endpoint, Key Vault and shared AES8 block arbiter.
// All ports are in clk. The data-plane adapter brings CDC acknowledgments
// into this domain and uses slot_revoking to fence new work immediately.
module sle_sec_subsystem #(
    parameter SHARED_GENERATION = 0,
    parameter PAIRED_WRITE = 0,
    parameter START_HANDOFF = 0
) (
    input wire clk,
    input wire resetn,
    input wire [15:0] s_axi_awaddr,
    input wire s_axi_awvalid,
    output wire s_axi_awready,
    input wire [31:0] s_axi_wdata,
    input wire [3:0] s_axi_wstrb,
    input wire s_axi_wvalid,
    output wire s_axi_wready,
    output wire [1:0] s_axi_bresp,
    output wire s_axi_bvalid,
    input wire s_axi_bready,
    input wire [15:0] s_axi_araddr,
    input wire s_axi_arvalid,
    output wire s_axi_arready,
    output wire [31:0] s_axi_rdata,
    output wire [1:0] s_axi_rresp,
    output wire s_axi_rvalid,
    input wire s_axi_rready,
    output wire command_done,

    // The binding authority supplies a stable, nonzero incarnation ID for
    // each full session/epoch/profile/connection/slot binding. Change the ID
    // or drop bound on binding loss. SK modes: 0 reverse, 1 raw, 2 ECB.
    input wire [7:0] slot_bound,
    input wire [511:0] slot_binding,
    input wire [15:0] slot_sk_mode,
    input wire [7:0] slot_local_first,
    output wire [7:0] slot_revoking,
    output reg [7:0] admission_fence,
    output wire commit_valid,
    input wire commit_ready,
    output wire [2:0] commit_slot,
    output wire [127:0] commit_key,
    output wire [63:0] commit_iv,
    output wire [63:0] commit_handle,
    output wire [63:0] commit_binding,
    input wire stop_req,
    output reg stop_done,
    output wire revoke_valid,
    output wire revoke_all,
    output reg [2:0] revoke_slot,
    // Each acknowledgment belongs to the currently asserted revoke request.
    // drain_done certifies ownership has retired and clear_done certifies
    // erasure of the resident data-plane record and any private CDC mailbox.
    input wire drain_done,
    input wire clear_done,

    input wire ccm_reserve,
    input wire ccm_aes_req,
    input wire ccm_aes_clear,
    output wire ccm_aes_cleared,
    output wire ccm_aes_idle,
    input wire [127:0] ccm_aes_key,
    input wire [127:0] ccm_aes_block,
    output wire ccm_aes_grant,
    output wire [127:0] ccm_aes_result,
    output wire ccm_aes_result_valid,
    output wire aes_reset_n,
    output wire aes_next,
    output wire [127:0] aes_key,
    output wire [127:0] aes_block,
    input wire aes_ready,
    input wire [127:0] aes_result,
    input wire aes_result_valid,

    // Full-entropy conditioner in clk, with explicit health failure.
    input wire entropy_valid,
    input wire entropy_error,
    input wire [255:0] entropy_word,
    output wire entropy_ready
);
  localparam [7:0] OK = 'h00, BAD_PARAM = 'h01, DISABLED = 'h02, BAD_BINDING = 'h03,
      BAD_STATE = 'h04, MISMATCH = 'h05, INVALID_POINT = 'h06, ENGINE_ERROR = 'h07, REVOKED = 'h08;
  localparam [5:0] IDLE = 0, DISPATCH = 1, KEYGEN_ALLOCATE = 2, KEY_FETCH = 4,
      KEY_CAPTURE = 5, AUTH_TAIL_FETCH = 6, AUTH_TAIL_CHECK = 7, AUTH_CTX_FETCH = 8,
      AUTH_CTX_CHECK = 9, KDF_START = 10, MSG_FETCH = 11, MSG_SEND = 12, KDF_RESULT = 13,
      SAVE_KEY = 14, SAVE_CTX_FETCH = 15, SAVE_CTX_STORE = 16, ERASE_DH = 17,
      IV_FETCH = 18, IV_CAPTURE = 19, COMMIT = 21, EXPECT_FETCH = 22,
      EXPECT_COMPARE = 23, CLEAN_STAGE = 24, FINISH = 25, REVOKE_DRAIN = 26, REVOKE_WIPE = 27,
      DRBG_SEED = 28, DRBG_SEED_WAIT = 29, DRBG_START = 30, DRBG_WAIT = 31,
      PRIV_STORE = 32, ECDH_START = 35,
      ECDH_WAIT = 36, PRIV_ERASE = 38, ECDH_CLEAR = 39,
      PEER_SAVE_FETCH = 41, PEER_SAVE_STORE = 42,
      CONFIRM_KEY_FETCH = 43, CONFIRM_KEY_CHECK = 44;
  localparam [6:0] VAULT_DH = 0, VAULT_MAC = 8, VAULT_LTK = 12, VAULT_PRIV = 22, VAULT_CTX = 32;

  reg  [5:0] state;
  wire [2:0] cfg_slot;
  wire [63:0] cfg_handle, vault_handle;
  wire [31:0] cfg_op, cfg_tag, cfg_length;
  reg [2:0] job_slot;
  reg [63:0] handle_counter, keygen_binding;
  reg [31:0] ack;
  reg [7:0] command, finish_code, status_code;
  reg job_pending, done, quiet, has_result_handle;
  reg [  7:0] result_length;
  reg [127:0] public_result;
  reg [  3:0] word_index;

  reg global_clear, stop_seen, stop_pending, data_cleared;
  reg  data_drained;
  wire aes_cleared;
  reg vault_cleared, ecdh_cleared, drbg_cleared;
  wire new_stop = stop_req && !stop_seen;
  wire revoking = state == REVOKE_DRAIN || state == REVOKE_WIPE;
  wire restart_clear = new_stop && !global_clear;
  wire [7:0] vault_revoking, binding_invalid, binding_lost;
  wire [7:0] binding_fence = binding_invalid | binding_lost;
  wire check_job_binding = job_pending && !revoking && !global_clear;
  wire lost_job = check_job_binding && binding_fence[job_slot];
  wire busy = state != IDLE;
  assign revoke_valid = resetn && revoking;
  assign revoke_all = global_clear;
  assign slot_revoking = global_clear || new_stop ? 8'hff :
      vault_revoking | binding_fence | (revoking ? 8'b1 << revoke_slot : 8'b0);
  wire ecdh_scrub_req = (state == REVOKE_WIPE || state == ECDH_CLEAR);
  wire drbg_scrub_req = revoking;
  wire ecdh_scrub_done, drbg_scrub_done;
  reg drbg_seeded;
  wire ecdh_busy, ecdh_done, ecdh_invalid_priv, ecdh_invalid_point;
  wire [3:0] ecdh_input_index, ecdh_result_index;
  wire ecdh_read_private, ecdh_read_peer, ecdh_write_result;
  wire [31:0] ecdh_shared, drbg_result, vault_data, vault_public_data;
  wire [31:0] private_scalar = vault_data;

  function [31:0] swap_word;
    input [31:0] word_value;
    begin
      swap_word = {word_value[7:0], word_value[15:8], word_value[23:16], word_value[31:24]};
    end
  endfunction

  function [127:0] swap_block;
    input [127:0] value;
    integer i;
    begin
      for (i = 0; i < 16; i = i + 1) swap_block[i*8+:8] = value[127-i*8-:8];
    end
  endfunction

  function [2:0] first_slot;
    input [7:0] mask;
    integer i;
    begin
      first_slot = 0;
      for (i = 7; i >= 0; i = i - 1) if (mask[i]) first_slot = i[2:0];
    end
  endfunction

  wire [3:0] out_word;
  wire public_read, stage_write, take_cmd;
  wire [ 5:0] write_address;
  wire [31:0] w_data;
  sle_sec_regs #(
      .PAIRED_WRITE (PAIRED_WRITE),
      .START_HANDOFF(START_HANDOFF)
  ) regs (
      .clk(clk),
      .resetn(resetn),
      .s_axi_awaddr(s_axi_awaddr),
      .s_axi_awvalid(s_axi_awvalid),
      .s_axi_awready(s_axi_awready),
      .s_axi_wdata(s_axi_wdata),
      .s_axi_wstrb(s_axi_wstrb),
      .s_axi_wvalid(s_axi_wvalid),
      .s_axi_wready(s_axi_wready),
      .s_axi_bresp(s_axi_bresp),
      .s_axi_bvalid(s_axi_bvalid),
      .s_axi_bready(s_axi_bready),
      .s_axi_araddr(s_axi_araddr),
      .s_axi_arvalid(s_axi_arvalid),
      .s_axi_arready(s_axi_arready),
      .s_axi_rdata(s_axi_rdata),
      .s_axi_rresp(s_axi_rresp),
      .s_axi_rvalid(s_axi_rvalid),
      .s_axi_rready(s_axi_rready),
      .busy(busy),
      .new_stop(new_stop),
      .binding_fence(|binding_fence),
      .wiping(state == REVOKE_WIPE),
      .quiet(quiet),
      .done(done),
      .has_result_handle(has_result_handle),
      .status_code(status_code),
      .result_length(result_length),
      .ack(ack),
      .vault_handle(vault_handle),
      .public_result_le(swap_block(public_result)),
      .vault_public_data(vault_public_data),
      .public_read(public_read),
      .out_word(out_word),
      .cfg_slot(cfg_slot),
      .cfg_handle(cfg_handle),
      .cfg_op(cfg_op),
      .cfg_tag(cfg_tag),
      .cfg_length(cfg_length),
      .take_cmd(take_cmd),
      .stage_write(stage_write),
      .write_address(write_address),
      .w_data(w_data)
  );

  wire [63:0] current_binding;
  wire handle_allocated, peer_key_valid;
  wire binding_reused, dhkey_valid, ltk_valid, peer_verified, sk_valid;
  wire vault_busy, vault_done;
  wire is_confirm, is_check, is_derive_ltk, is_derive_sk;
  wire is_revoke, is_scrub_all, is_keygen, is_ecdh;
  wire public_key_confirm, auth_check, scope_live, admitted;
  wire [ 1:0] sk_mode;
  wire [ 7:0] dispatch_code;
  wire [47:0] written;
  sle_sec_dispatch #(
      .OK(OK),
      .BAD_PARAM(BAD_PARAM),
      .DISABLED(DISABLED),
      .BAD_BINDING(BAD_BINDING),
      .BAD_STATE(BAD_STATE)
  ) dispatch (
      .command(command),
      .cfg_tag(cfg_tag),
      .cfg_op(cfg_op),
      .cfg_length(cfg_length),
      .cfg_handle(cfg_handle),
      .vault_handle(vault_handle),
      .handle_counter(handle_counter),
      .current_binding(current_binding),
      .job_slot(job_slot),
      .written(written),
      .slot_bound(slot_bound[job_slot]),
      .slot_revoking(slot_revoking[job_slot]),
      .bound_sk_mode(slot_sk_mode[job_slot*2+:2]),
      .handle_allocated(handle_allocated),
      .binding_reused(binding_reused),
      .dhkey_valid(dhkey_valid),
      .ltk_valid(ltk_valid),
      .peer_verified(peer_verified),
      .sk_valid(sk_valid),
      .is_confirm(is_confirm),
      .is_check(is_check),
      .is_derive_ltk(is_derive_ltk),
      .is_derive_sk(is_derive_sk),
      .is_revoke(is_revoke),
      .is_scrub_all(is_scrub_all),
      .is_keygen(is_keygen),
      .is_ecdh(is_ecdh),
      .scope_live(scope_live),
      .public_key_confirm(public_key_confirm),
      .auth_check(auth_check),
      .sk_mode(sk_mode),
      .dispatch_code(dispatch_code),
      .admitted(admitted)
  );

  reg [7:0] byte_index;
  reg mac_written, differs;
  reg [127:0] work_key, work_result;
  reg [63:0] work_iv;
  wire stage_clean;
  wire [31:0] stage_data;
  wire [7:0] context_index, message_length, stage_byte, kdf_byte, context_byte;
  wire [2:0] kdf_op;
  sle_sec_staging staging (
      .clk(clk),
      .resetn(resetn),
      .stage_write(stage_write),
      .write_address(write_address),
      .w_data(w_data),
      .clear_mask(state == DISPATCH),
      .erase(state == CLEAN_STAGE),
      .restart_clear(restart_clear),
      .revoking(revoking),
      .written(written),
      .stage_clean(stage_clean),
      .stage_data(stage_data),
      .confirm_key_fetch(state == CONFIRM_KEY_FETCH),
      .ecdh_wait(state == ECDH_WAIT),
      .peer_save_fetch(state == PEER_SAVE_FETCH),
      .key_fetch(state == KEY_FETCH),
      .auth_tail_fetch(state == AUTH_TAIL_FETCH),
      .auth_ctx_fetch(state == AUTH_CTX_FETCH),
      .msg_fetch(state == MSG_FETCH),
      .save_ctx_fetch(state == SAVE_CTX_FETCH),
      .iv_fetch(state == IV_FETCH),
      .expect_fetch(state == EXPECT_FETCH),
      .expect_compare(state == EXPECT_COMPARE),
      .auth_ctx_check(state == AUTH_CTX_CHECK),
      .word_index(word_index),
      .ecdh_input_index(ecdh_input_index),
      .ecdh_read_peer(ecdh_read_peer),
      .byte_index(byte_index),
      .public_key_confirm(public_key_confirm),
      .auth_check(auth_check),
      .is_check(is_check),
      .derive_ltk(is_derive_ltk),
      .derive_sk(is_derive_sk),
      .sk_mode(sk_mode),
      .mac_written(mac_written),
      .local_first(slot_local_first[job_slot]),
      .vault_data(vault_data),
      .context_index(context_index),
      .message_length(message_length),
      .stage_byte(stage_byte),
      .kdf_byte(kdf_byte),
      .kdf_op(kdf_op),
      .context_byte(context_byte)
  );

`ifndef SYNTHESIS
  // Keep the physical erase check connected to the actual BRAM words.
  wire [31:0] staging_words[0:47];
  genvar word_no;
  generate
    for (word_no = 0; word_no < 48; word_no = word_no + 1) begin : observe_staging
      assign staging_words[word_no] = staging.staging_words[word_no];
    end
  endgenerate
`endif

  wire [7:0] expected_byte = work_result[127-{byte_index[3:0], 3'b0}-:8];
  wire unequal = stage_byte != expected_byte;
  wire confirm_local = slot_local_first[job_slot] != byte_index[4];
  wire confirm_key_mismatch = (confirm_local || peer_key_valid) && stage_data != vault_public_data;
  wire xy_write_local = state == ECDH_WAIT && is_keygen && ecdh_write_result;
  wire xy_write_peer = state == PEER_SAVE_STORE;
  wire xy_confirm_read = state == CONFIRM_KEY_FETCH;
  wire [4:0] xy_index = xy_write_local ? {1'b0, ecdh_result_index} :
      xy_write_peer ? {1'b1, word_index} :
      xy_confirm_read ? {!confirm_local, byte_index[3:0]} : {1'b0, out_word};
  reg [6:0] vault_index;
  reg vault_read, vault_write;
  reg [31:0] vault_write_data;
  always @* begin
    vault_index = 0;
    vault_read = 0;
    vault_write = 0;
    vault_write_data = stage_data;
    case (state)
      ECDH_WAIT: begin
        if (ecdh_write_result) begin
          vault_index = VAULT_DH + {3'b0, ecdh_result_index};
          vault_write = is_ecdh;
          vault_write_data = ecdh_shared;
        end else begin
          vault_index = VAULT_PRIV + {4'b0, ecdh_input_index[2:0]};
          vault_read  = ecdh_read_private;
        end
      end
      PRIV_STORE, PRIV_ERASE: begin
        vault_index = VAULT_PRIV + {4'b0, word_index[2:0]};
        vault_write = 1;
        vault_write_data = state == PRIV_STORE ? drbg_result : 32'b0;
      end
      KEY_FETCH: begin
        vault_index = (is_derive_ltk ? VAULT_DH : auth_check ? VAULT_MAC : VAULT_LTK) +
            {2'b0, word_index};
        vault_read = !public_key_confirm;
      end
      AUTH_CTX_FETCH: begin
        vault_index = VAULT_CTX + context_index[7:2];
        vault_read  = byte_index < 16 || byte_index >= 41;
      end
      SAVE_KEY: begin
        vault_index = (mac_written ? VAULT_LTK : VAULT_MAC) + {2'b0, word_index};
        vault_write_data = swap_word(work_result[127-{word_index[1:0], 5'b0}-:32]);
        vault_write = 1;
      end
      SAVE_CTX_STORE: begin
        vault_index = VAULT_CTX + {2'b0, word_index};
        vault_write = 1;
      end
      ERASE_DH: begin
        vault_index = VAULT_DH + {2'b0, word_index};
        vault_write_data = 0;
        vault_write = 1;
      end
      default: ;
    endcase
  end

  wire job_live = !restart_clear && !lost_job;
  // Dispatch validates the descriptor and latches its binding before it
  // can feed the vault write enables. A changed slot must be retried with
  // a new command even when the slot has no handle yet.
  wire allocate = state == KEYGEN_ALLOCATE && job_live && scope_live &&
      current_binding == keygen_binding;
  wire commit = commit_valid && commit_ready;
  wire vault_scrub = state == REVOKE_DRAIN && (data_drained || drain_done) && !vault_busy && !restart_clear;
  sle_sec_key_vault #(
      .SHARED_GENERATION(SHARED_GENERATION)
  ) vault (
      .clk(clk),
      .resetn(resetn),
      .slot(job_slot),
      .slot_bound(slot_bound),
      .slot_binding(slot_binding),
      .binding_lost(binding_lost),
      .binding_invalid(binding_invalid),
      .slot_revoking(vault_revoking),
      .handle(vault_handle),
      .handle_allocated(handle_allocated),
      .current_binding(current_binding),
      .binding_reused(binding_reused),
      .peer_key_valid(peer_key_valid),
      .dhkey_valid(dhkey_valid),
      .ltk_valid(ltk_valid),
      .peer_verified(peer_verified),
      .sk_valid(sk_valid),
      .allocate(allocate),
      .set_peer_key(job_live && state == PEER_SAVE_STORE && word_index == 15),
      .new_handle(handle_counter),
      .set_dhkey(job_live && state == ECDH_WAIT && ecdh_done && is_ecdh &&
                 !ecdh_invalid_point && !ecdh_invalid_priv),
      .set_ltk(job_live && state == ERASE_DH && word_index == 7),
      .verify_peer(job_live && state == EXPECT_COMPARE && byte_index == 15 &&
                   !differs && !unequal && auth_check),
      .set_sk(commit),
      .word_index(vault_index),
      .word_read(vault_read && job_live),
      .word_write(vault_write && job_live),
      .write_data(vault_write_data),
      .read_data(vault_data),
      .public_index(xy_index),
      .public_read((xy_confirm_read || public_read) && job_live),
      .public_write((xy_write_local || xy_write_peer) && job_live),
      .public_write_data(xy_write_local ? ecdh_shared : stage_data),
      .public_data(vault_public_data),
      .clear_read(state == CLEAN_STAGE || revoking || !job_live),
      .scrub_req(vault_scrub),
      .scrub_all(global_clear),
      .scrub_slot(revoke_slot),
      .scrub_busy(vault_busy),
      .scrub_done(vault_done)
  );

  assign commit_valid = resetn && state == COMMIT && job_live;
  assign commit_slot = job_slot;
  assign commit_key = commit_valid ? work_result : 128'b0;
  assign commit_iv = commit_valid ? work_iv : 64'b0;
  assign commit_handle = commit_valid ? vault_handle : 64'b0;
  assign commit_binding = commit_valid ? current_binding : 64'b0;

  wire kdf_ready, kdf_reject, kdf_in_ready, kdf_result_valid, kdf_scrub_done;
  wire [127:0] kdf_result;
  wire kdf_req, kdf_grant, kdf_aes_result_valid;
  wire [127:0] kdf_key, kdf_block;
  sle_sec_kdf kdf (
      .clk(clk),
      .rst(!resetn),
      .start(state == KDF_START && job_live),
      .ready(kdf_ready),
      .reject(kdf_reject),
      .operation(kdf_op),
      .key(work_key),
      .length(message_length),
      .in_valid(state == MSG_SEND && job_live),
      .in_ready(kdf_in_ready),
      .in_data(kdf_byte),
      .result_valid(kdf_result_valid),
      .result_ready(state == KDF_RESULT && job_live),
      .result(kdf_result),
      .abort(!job_live),
      .scrub_req(revoking),
      .scrub_done(kdf_scrub_done),
      .aes_req(kdf_req),
      .aes_grant(kdf_grant),
      .aes_key(kdf_key),
      .aes_block(kdf_block),
      .aes_result(aes_result),
      .aes_result_valid(kdf_aes_result_valid)
  );

  wire drbg_done, drbg_valid, drbg_reseed_required, drbg_req, drbg_grant;
  wire drbg_aes_result_valid;
  wire [127:0] drbg_key, drbg_block;
  sle_sec_ecdh_p256 #(
      .WORD_PORT(1)
  ) ecdh (
      .clk(clk),
      .reset_n(resetn),
      .start(state == ECDH_START && job_live),
      .keygen(is_keygen),
      .priv(256'b0),
      .peer_x(256'b0),
      .peer_y(256'b0),
      .input_index(ecdh_input_index),
      .read_private(ecdh_read_private),
      .read_peer(ecdh_read_peer),
      .private_word(private_scalar),
      .peer_word(stage_data),
      .write_result(ecdh_write_result),
      .result_index(ecdh_result_index),
      .result_word(ecdh_shared),
      .busy(ecdh_busy),
      .done(ecdh_done),
      .err_invalid_priv(ecdh_invalid_priv),
      .err_invalid_point(ecdh_invalid_point),
      .pub_x(),
      .pub_y(),
      .shared_x(),
      .scrub_req(ecdh_scrub_req),
      .scrub_done(ecdh_scrub_done)
  );
  sle_sec_drbg #(
      .WORD_OUTPUT(1)
  ) drbg (
      .clk(clk),
      .reset_n(resetn),
      .reseed(state == DRBG_SEED && job_live),
      .generate_req(state == DRBG_START && job_live),
      .generate_256(1'b1),
      .generate_private(1'b1),
      .entropy_valid(entropy_valid && !entropy_error),
      .entropy_ready(entropy_ready),
      .entropy_word(entropy_word),
      .busy(),
      .done(drbg_done),
      .result_valid(drbg_valid),
      .result(),
      .result_index(word_index[2:0]),
      .result_release(state == PRIV_STORE && word_index == 7),
      .result_word(drbg_result),
      .err_unseeded(),
      .err_reseed_required(drbg_reseed_required),
      .aes_req(drbg_req),
      .aes_grant(drbg_grant),
      .aes_key(drbg_key),
      .aes_block(drbg_block),
      .aes_result(aes_result),
      .aes_result_valid(drbg_aes_result_valid),
      .scrub_req(drbg_scrub_req),
      .scrub_done(drbg_scrub_done)
  );

  // Only the local KDF phase drives the wide scratch result. Live binding
  // still fences commit and vault access in the current cycle. If a KDF
  // result coincides with cancellation, REVOKE_DRAIN clears this private
  // scratch on its first edge before the erase operation can finish.
  always @(posedge clk) begin
    if (!resetn || state == CLEAN_STAGE || revoking || (state == SAVE_KEY && word_index == 3))
      work_result <= 0;
    else if (state == KDF_RESULT && kdf_result_valid && !is_confirm)
      work_result <= is_derive_sk && sk_mode != 1 ? swap_block(kdf_result) : kdf_result;
  end

  wire explicit_revoke = state == DISPATCH && admitted && is_revoke;
  wire explicit_clear = state == DISPATCH && admitted && is_scrub_all;
  wire idle_loss = state == IDLE && (|binding_fence);
  wire auth_failed = state == EXPECT_COMPARE && byte_index == 15 && (differs || unequal);
  wire engine_failed = (kdf_reject && job_pending && !revoking) ||
      (state == ECDH_WAIT && ecdh_done && ecdh_invalid_priv) ||
      (entropy_error && is_keygen && job_pending && !revoking &&
       state != DISPATCH && state != CLEAN_STAGE && state != FINISH) ||
      (state == DRBG_WAIT && drbg_done && !drbg_valid && !drbg_reseed_required);
  wire restart_revoke = restart_clear || explicit_clear || explicit_revoke || idle_loss ||
      lost_job || auth_failed || engine_failed;

  sle_sec_aes_arbiter aes_arbiter (
      .clk(clk),
      .resetn(resetn),
      .background_blocked(global_clear || new_stop || revoking),
      .wipe_req(state == REVOKE_WIPE && !restart_clear && kdf_scrub_done),
      .restart_revoke(restart_revoke),
      .aes_cleared(aes_cleared),
      .kdf_req(kdf_req),
      .drbg_req(drbg_req),
      .kdf_key(kdf_key),
      .kdf_block(kdf_block),
      .drbg_key(drbg_key),
      .drbg_block(drbg_block),
      .kdf_grant(kdf_grant),
      .drbg_grant(drbg_grant),
      .kdf_aes_result_valid(kdf_aes_result_valid),
      .drbg_aes_result_valid(drbg_aes_result_valid),
      .ccm_reserve(ccm_reserve),
      .ccm_aes_req(ccm_aes_req),
      .ccm_aes_clear(ccm_aes_clear),
      .ccm_aes_cleared(ccm_aes_cleared),
      .ccm_aes_idle(ccm_aes_idle),
      .ccm_aes_key(ccm_aes_key),
      .ccm_aes_block(ccm_aes_block),
      .ccm_aes_grant(ccm_aes_grant),
      .ccm_aes_result(ccm_aes_result),
      .ccm_aes_result_valid(ccm_aes_result_valid),
      .aes_reset_n(aes_reset_n),
      .aes_next(aes_next),
      .aes_key(aes_key),
      .aes_block(aes_block),
      .aes_ready(aes_ready),
      .aes_result(aes_result),
      .aes_result_valid(aes_result_valid)
  );

  // Predecode the transitions into COMMIT and REVOKE_DRAIN so the
  // registered transport fence closes on the first edge of either state.
  // Binding loss already identifies every affected slot in slot_revoking.
  wire entering_commit = state == IV_CAPTURE && word_index == 2;
  wire fence_job = entering_commit || (state == COMMIT && !commit_ready) ||
      explicit_revoke || auth_failed || engine_failed;
  always @(posedge clk)
    if (!resetn || explicit_clear) admission_fence <= 8'hff;
    else admission_fence <= slot_revoking | (fence_job ? 8'b1 << job_slot : 8'b0);
  assign command_done = state == FINISH && job_pending && !restart_revoke;

  // Only an authorized CONFIRM may publish a KDF result. Keep the public
  // register independent of private CHECK and key derivation scratch.
  wire clear_public = !resetn || new_stop || idle_loss || take_cmd ||
      (command_done && finish_code != OK);
  wire capture_public = state == KDF_RESULT && kdf_result_valid && is_confirm && !restart_revoke;
  always @(posedge clk) begin
    if (clear_public) public_result <= 0;
    else if (capture_public) public_result <= kdf_result;
  end

  always @(posedge clk) begin
    if (!resetn) begin
      state <= REVOKE_DRAIN;
      command <= 0;
      job_slot <= 0;
      handle_counter <= 1;
      keygen_binding <= 0;
      has_result_handle <= 0;
      status_code <= 0;
      finish_code <= 0;
      ack <= 0;
      job_pending <= 0;
      done <= 0;
      quiet <= 0;
      result_length <= 0;
      drbg_seeded <= 0;
      global_clear <= 1;
      revoke_slot <= 0;
      stop_seen <= 0;
      stop_pending <= 0;
      stop_done <= 0;
      data_drained <= 0;
      data_cleared <= 0;
      vault_cleared <= 0;
      ecdh_cleared <= 0;
      drbg_cleared <= 0;
      word_index <= 0;
      byte_index <= 0;
      mac_written <= 0;
      differs <= 0;
      work_key <= 0;
      work_iv <= 0;
    end else begin
      stop_seen <= stop_req;
      if (!stop_req) stop_done <= 0;
      if (new_stop) stop_pending <= 1;
      if (new_stop || idle_loss) begin
        done <= 0;
        ack <= 0;
        status_code <= 0;
        has_result_handle <= 0;
        result_length <= 0;
      end

      if (state == CLEAN_STAGE || revoking || !job_live) begin
        work_key <= 0;
        work_iv  <= 0;
        differs  <= 0;
      end
      if (revoking) begin
        if (drain_done) data_drained <= 1;
        if (clear_done) data_cleared <= 1;
      end
      if (vault_done && state == REVOKE_WIPE) vault_cleared <= 1;
      if (ecdh_scrub_req && ecdh_scrub_done) ecdh_cleared <= 1;
      if (drbg_scrub_req) begin
        drbg_seeded <= 0;
        if (drbg_scrub_done) drbg_cleared <= 1;
      end

      if (restart_revoke) begin
        global_clear <= restart_clear || explicit_clear;
        revoke_slot <= restart_clear || explicit_clear ? 3'b0 : idle_loss ? first_slot(
            binding_fence
        ) : job_slot;
        state <= REVOKE_DRAIN;
        data_drained <= 0;
        data_cleared <= 0;
        vault_cleared <= 0;
        ecdh_cleared <= 0;
        // STOP can broaden a slot revoke without releasing the DRBG scrub hold.
        drbg_cleared <= restart_clear && revoking && (drbg_cleared || drbg_scrub_done);
        finish_code <= restart_clear || lost_job ? REVOKED :
            auth_failed ? MISMATCH : engine_failed ? ENGINE_ERROR : OK;
        if (restart_clear) quiet <= 0;
      end else begin
        case (state)
          IDLE:
          if (take_cmd) begin
            command <= w_data[31:8] == 0 ? w_data[7:0] : 8'b0;
            job_slot <= cfg_slot;
            job_pending <= 1;
            done <= 0;
            status_code <= 0;
            ack <= 0;
            has_result_handle <= 0;
            result_length <= 0;
            state <= DISPATCH;
          end
          DISPATCH: begin
            word_index  <= 0;
            byte_index  <= 0;
            mac_written <= 0;
            finish_code <= dispatch_code;
            if (!admitted) state <= CLEAN_STAGE;
            else if (is_keygen) begin
              keygen_binding <= current_binding;
              state <= KEYGEN_ALLOCATE;
            end else if (is_ecdh) state <= ECDH_START;
            else if (public_key_confirm) state <= CONFIRM_KEY_FETCH;
            else state <= auth_check ? AUTH_TAIL_FETCH : KEY_FETCH;
          end
          KEYGEN_ALLOCATE:
          if (allocate) begin
            handle_counter <= handle_counter + 1'b1;
            has_result_handle <= 1;
            quiet <= 0;
            state <= drbg_seeded ? DRBG_START : DRBG_SEED;
          end else begin
            finish_code <= REVOKED;
            state <= CLEAN_STAGE;
          end
          DRBG_SEED: state <= DRBG_SEED_WAIT;
          DRBG_SEED_WAIT:
          if (drbg_done) begin
            drbg_seeded <= 1;
            state <= DRBG_START;
          end
          DRBG_START: state <= DRBG_WAIT;
          DRBG_WAIT:
          if (drbg_done) begin
            if (drbg_valid) begin
              state <= PRIV_STORE;
            end else if (drbg_reseed_required) state <= DRBG_SEED;
          end
          PRIV_STORE: begin
            word_index <= word_index + 1'b1;
            if (word_index == 7) state <= ECDH_START;
          end
          ECDH_START:
          if (!ecdh_busy) begin
            state <= ECDH_WAIT;
          end
          ECDH_WAIT:
          if (ecdh_done) begin
            word_index <= 0;
            if (ecdh_invalid_point) begin
              finish_code <= INVALID_POINT;
              state <= ECDH_CLEAR;
            end else if (is_keygen) begin
              result_length <= 64;
              state <= ECDH_CLEAR;
            end else state <= PRIV_ERASE;
          end
          PRIV_ERASE: begin
            word_index <= word_index + 1'b1;
            if (word_index == 7) begin
              word_index <= 0;
              state <= PEER_SAVE_FETCH;
            end
          end
          PEER_SAVE_FETCH: state <= PEER_SAVE_STORE;
          PEER_SAVE_STORE: begin
            word_index <= word_index + 1'b1;
            state <= word_index == 15 ? ECDH_CLEAR : PEER_SAVE_FETCH;
          end
          CONFIRM_KEY_FETCH: state <= CONFIRM_KEY_CHECK;
          CONFIRM_KEY_CHECK:
          if (confirm_key_mismatch) begin
            finish_code <= BAD_PARAM;
            state <= CLEAN_STAGE;
          end else begin
            byte_index <= byte_index + 1'b1;
            state <= byte_index == 31 ? KEY_FETCH : CONFIRM_KEY_FETCH;
          end
          ECDH_CLEAR: if (ecdh_scrub_done) state <= CLEAN_STAGE;
          AUTH_TAIL_FETCH: state <= AUTH_TAIL_CHECK;
          AUTH_TAIL_CHECK:
          if (stage_data[31:8] == 0) state <= AUTH_CTX_FETCH;
          else begin
            finish_code <= BAD_PARAM;
            state <= CLEAN_STAGE;
          end
          AUTH_CTX_FETCH: state <= AUTH_CTX_CHECK;
          AUTH_CTX_CHECK:
          if (stage_byte != context_byte) begin
            finish_code <= BAD_PARAM;
            state <= CLEAN_STAGE;
          end else if (byte_index == 52) state <= KEY_FETCH;
          else begin
            byte_index <= byte_index + 1'b1;
            state <= AUTH_CTX_FETCH;
          end
          KEY_FETCH: state <= KEY_CAPTURE;
          KEY_CAPTURE: begin
            work_key <= {work_key[95:0], swap_word(public_key_confirm ? stage_data : vault_data)};
            word_index <= word_index + 1'b1;
            state <= word_index == 3 ? KDF_START : KEY_FETCH;
          end
          KDF_START:
          if (kdf_ready) begin
            byte_index <= 0;
            state <= MSG_FETCH;
          end
          MSG_FETCH: state <= MSG_SEND;
          MSG_SEND:
          if (kdf_in_ready) begin
            byte_index <= byte_index + 1'b1;
            state <= byte_index + 8'd1 == message_length ? KDF_RESULT : MSG_FETCH;
          end
          KDF_RESULT:
          if (kdf_result_valid) begin
            byte_index <= 0;
            word_index <= 0;
            case (1'b1)
              is_confirm: begin
                result_length <= 16;
                state <= CLEAN_STAGE;
              end
              is_check: begin
                differs <= 0;
                state   <= EXPECT_FETCH;
              end
              default: begin
                state <= is_derive_sk ? IV_FETCH : SAVE_KEY;
              end
            endcase
            if (!is_derive_ltk || mac_written) work_key <= 0;
          end
          EXPECT_FETCH: state <= EXPECT_COMPARE;
          EXPECT_COMPARE: begin
            differs <= differs || unequal;
            byte_index <= byte_index + 1'b1;
            state <= byte_index == 15 ? CLEAN_STAGE : EXPECT_FETCH;
          end
          SAVE_KEY:
          if (word_index != 3) word_index <= word_index + 1'b1;
          else begin
            word_index <= 0;
            if (mac_written) state <= SAVE_CTX_FETCH;
            else begin
              mac_written <= 1;
              state <= KDF_START;
            end
          end
          SAVE_CTX_FETCH: state <= SAVE_CTX_STORE;
          SAVE_CTX_STORE:
          if (word_index == 10) begin
            word_index <= 0;
            state <= ERASE_DH;
          end else begin
            word_index <= word_index + 1'b1;
            state <= SAVE_CTX_FETCH;
          end
          ERASE_DH: begin
            word_index <= word_index + 1'b1;
            state <= word_index == 7 ? CLEAN_STAGE : ERASE_DH;
          end
          IV_FETCH: state <= IV_CAPTURE;
          IV_CAPTURE:
          if (word_index == 2) begin
            work_iv[63:32] <= work_iv[63:32] ^ swap_word(stage_data);
            word_index <= 0;
            state <= COMMIT;
          end else begin
            if (word_index == 0) work_iv[63:32] <= swap_word(stage_data);
            else work_iv[31:0] <= swap_word(stage_data);
            word_index <= word_index + 1'b1;
            state <= IV_FETCH;
          end
          COMMIT: if (commit) state <= CLEAN_STAGE;
          CLEAN_STAGE: if (stage_clean) state <= FINISH;
          REVOKE_DRAIN: if (vault_scrub) state <= REVOKE_WIPE;
          REVOKE_WIPE:
          if (stage_clean && data_cleared && vault_cleared && aes_cleared &&
              (ecdh_cleared && drbg_cleared))
            state <= FINISH;
          FINISH: begin
            if (job_pending) begin
              ack <= cfg_tag;
              status_code <= finish_code;
              done <= 1;
              job_pending <= 0;
              if (finish_code != OK) begin
                has_result_handle <= 0;
                result_length <= 0;
              end
            end
            if (global_clear) begin
              quiet <= 1;
              global_clear <= 0;
              if (stop_pending || new_stop) begin
                stop_done <= 1;
                stop_pending <= 0;
              end
            end
            state <= IDLE;
          end
          default: state <= IDLE;
        endcase
      end
    end
  end
endmodule
