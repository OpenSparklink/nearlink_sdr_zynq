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
    output reg [1:0] s_axi_bresp,
    output reg s_axi_bvalid,
    input wire s_axi_bready,
    input wire [15:0] s_axi_araddr,
    input wire s_axi_arvalid,
    output wire s_axi_arready,
    output reg [31:0] s_axi_rdata,
    output reg [1:0] s_axi_rresp,
    output reg s_axi_rvalid,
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
    output reg [127:0] aes_key,
    output reg [127:0] aes_block,
    input wire aes_ready,
    input wire [127:0] aes_result,
    input wire aes_result_valid,

    // Full-entropy conditioner in clk, with explicit health failure.
    input wire entropy_valid,
    input wire entropy_error,
    input wire [255:0] entropy_word,
    output wire entropy_ready
);
  localparam [15:0] SEC_ABI = 'h0400, SEC_CAPS = 'h0404, SEC_CMD = 'h0408,
      SEC_STATUS = 'h040c, SEC_SLOT = 'h0410, SEC_HANDLE_LO = 'h0414,
      SEC_HANDLE_HI = 'h0418, SEC_OP = 'h041c, SEC_TAG = 'h0420, SEC_ACK = 'h0424,
      SEC_RESULT_HANDLE_LO = 'h0428, SEC_RESULT_HANDLE_HI = 'h042c, SEC_LENGTH = 'h0430,
      SEC_RESULT_LENGTH = 'h0434, SEC_PUBLIC_IN = 'h0440, SEC_PUBLIC_OUT = 'h04c0,
      SEC_DHKEY_IN = 'h0500, SEC_CONFIRM_NONCE_IN = 'h0520, SEC_CONFIRM_EXPECTED_IN = 'h0530;

  localparam [7:0] LOAD_DHKEY = 'h01, CONFIRM = 'h02, CHECK = 'h03, DERIVE_LTK = 'h04,
      DERIVE_SK = 'h05, REVOKE = 'h06, SCRUB_ALL = 'h07, KEYGEN = 'h10, ECDH = 'h11;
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
  localparam [5:0] STAGE_NONCE = 40, STAGE_EXPECTED = 44, STAGE_LAST = 47;

  reg [5:0] state;
  reg [2:0] cfg_slot, job_slot;
  reg [63:0] cfg_handle, handle_counter, keygen_binding;
  reg [31:0] cfg_op, cfg_tag, cfg_length, ack;
  reg [7:0] command, finish_code, status_code;
  reg job_pending, done, quiet, has_result_handle;
  reg [7:0] result_length;
  reg [127:0] public_result;
  reg [47:0] written;
  reg stage_clean;
  reg [5:0] clean_index;
  reg [3:0] word_index;

  reg global_clear, stop_seen, stop_pending, data_cleared;
  reg data_drained, aes_scrub_owned;
  reg aes_cleared, vault_cleared, ecdh_cleared, drbg_cleared;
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

  // AXI-Lite write address and data may arrive independently. Scrub fences
  // invalidate an incomplete write, including any held secret W data.
  reg aw_held, w_held, aw_blocked, w_blocked;
  reg [15:0] held_addr;
  wire [15:0] aw_addr = PAIRED_WRITE ? s_axi_awaddr : held_addr;
  reg [31:0] held_data;
  wire [31:0] w_data = PAIRED_WRITE ? s_axi_wdata : held_data;
  reg [3:0] held_strb;
  wire [3:0] w_strb = PAIRED_WRITE ? s_axi_wstrb : held_strb;
  wire write_pending = (PAIRED_WRITE ? s_axi_awvalid && s_axi_wvalid : aw_held && w_held) && !s_axi_bvalid;
  wire public_window = aw_addr >= SEC_PUBLIC_IN && aw_addr < SEC_PUBLIC_OUT;

  wire nonce_window = aw_addr >= SEC_CONFIRM_NONCE_IN && aw_addr < SEC_CONFIRM_EXPECTED_IN;
  wire expected_window = aw_addr >= SEC_CONFIRM_EXPECTED_IN && aw_addr < 16'h0540;
  wire stage_window = public_window || nonce_window || expected_window;
  wire write_config = aw_addr == SEC_SLOT || aw_addr == SEC_HANDLE_LO ||
      aw_addr == SEC_HANDLE_HI || aw_addr == SEC_OP || aw_addr == SEC_TAG ||
      aw_addr == SEC_LENGTH || aw_addr == SEC_CMD;
  // Busy rejects configuration writes through FINISH, so cfg_tag stays stable
  // from command acceptance through ACK, including a revoke or STOP.
  wire wr_err = busy || new_stop || (|binding_fence) || (!PAIRED_WRITE && (aw_blocked || w_blocked)) ||
      aw_addr[1:0] != 0 || w_strb != 4'hf || !(stage_window || write_config);
  wire write_ok = write_pending && !wr_err;
  wire stage_write = write_ok && stage_window;
  wire take_cmd = write_ok && aw_addr == SEC_CMD;
  wire [5:0] public_address = aw_addr[7:2] - 6'd16;
  wire [5:0] write_address = public_window ? public_address :

      nonce_window ? STAGE_NONCE + {4'b0, aw_addr[3:2]} :
      STAGE_EXPECTED + {4'b0, aw_addr[3:2]};

  reg rd_err;
  reg [31:0] rd_data;
  wire [63:0] vault_handle;
  wire [3:0] out_word = s_axi_araddr[5:2];
  reg public_read_pending;
  wire public_access_live = !new_stop && !(|binding_fence);
  wire public_read = state == IDLE && done && public_access_live && result_length == 64 &&
      s_axi_araddr >= SEC_PUBLIC_OUT && s_axi_araddr < SEC_DHKEY_IN && s_axi_araddr[1:0] == 0;
  always @* begin
    rd_data = 0;
    rd_err  = 0;
    case (s_axi_araddr)
      SEC_ABI: rd_data = 32'h00010000;
      SEC_CAPS: rd_data = START_HANDOFF ? 32'h00000035 : 32'h00000005;
      SEC_STATUS: rd_data = {16'b0, status_code, 4'b0, state == REVOKE_WIPE, quiet, done, busy};
      SEC_SLOT: rd_data = {29'b0, cfg_slot};
      SEC_HANDLE_LO: rd_data = cfg_handle[31:0];
      SEC_HANDLE_HI: rd_data = cfg_handle[63:32];
      SEC_OP: rd_data = cfg_op;
      SEC_TAG: rd_data = cfg_tag;
      SEC_ACK: rd_data = ack;
      SEC_RESULT_HANDLE_LO: if (done && has_result_handle) rd_data = vault_handle[31:0];
      SEC_RESULT_HANDLE_HI: if (done && has_result_handle) rd_data = vault_handle[63:32];
      SEC_LENGTH: rd_data = cfg_length;
      SEC_RESULT_LENGTH: if (done) rd_data = {24'b0, result_length};
      SEC_CMD: ;
      default:
      if (s_axi_araddr[1:0] != 0) rd_err = 1;
      else if (s_axi_araddr >= SEC_PUBLIC_OUT && s_axi_araddr < SEC_DHKEY_IN) begin
        if (done && !new_stop && {2'b0, out_word, 2'b0} < result_length)
          rd_data = result_length == 64 ? 32'b0 : swap_word(
            public_result[127-{out_word[1:0], 5'b0}-:32]
          );
      end else if ((s_axi_araddr >= SEC_PUBLIC_IN && s_axi_araddr < SEC_PUBLIC_OUT) ||
                   (s_axi_araddr >= SEC_CONFIRM_NONCE_IN && s_axi_araddr < 16'h0540)) begin
        rd_data = 0;
      end else rd_err = 1;
    endcase
  end

  assign s_axi_awready = resetn && (PAIRED_WRITE ? s_axi_wvalid : !aw_held) && !s_axi_bvalid;
  assign s_axi_wready  = resetn && (PAIRED_WRITE ? s_axi_awvalid : !w_held) && !s_axi_bvalid;
  assign s_axi_arready = resetn && !s_axi_rvalid && !public_read_pending;
  always @(posedge clk) begin
    if (!resetn) begin
      aw_held <= 0;
      w_held <= 0;
      aw_blocked <= 0;
      w_blocked <= 0;
      held_addr <= 0;
      held_data <= 0;
      held_strb <= 0;
      s_axi_bvalid <= 0;
      s_axi_bresp <= 0;
      s_axi_rvalid <= 0;
      public_read_pending <= 0;
      s_axi_rresp <= 0;
      s_axi_rdata <= 0;
    end else begin
      if (s_axi_bready) s_axi_bvalid <= 0;
      if (s_axi_rready) s_axi_rvalid <= 0;
      if (s_axi_awready && s_axi_awvalid) begin
        held_addr <= s_axi_awaddr;
        aw_held <= 1;
        aw_blocked <= busy || new_stop || (|binding_fence);
      end
      if (s_axi_wready && s_axi_wvalid) begin
        w_held <= 1;
        w_blocked <= busy || new_stop || (|binding_fence);
        held_data <= busy || new_stop || (|binding_fence) ? 32'b0 : s_axi_wdata;
        held_strb <= s_axi_wstrb;
      end
      if (new_stop || (|binding_fence)) begin
        aw_blocked <= 1;
        w_blocked  <= 1;
        held_data  <= 0;
      end
      if (write_pending) begin
        aw_held <= 0;
        w_held <= 0;
        held_data <= 0;
        s_axi_bvalid <= 1;
        s_axi_bresp <= wr_err ? 2'b10 : 2'b00;
      end
      if (public_read_pending) begin
        // Recheck the fence after AR, before exposing the registered XY word.
        s_axi_rdata <= public_access_live ? vault_public_data : 32'b0;
        s_axi_rvalid <= 1;
        public_read_pending <= 0;
      end
      if (s_axi_arready && s_axi_arvalid) begin
        public_read_pending <= public_read;
        s_axi_rvalid <= !public_read;
        s_axi_rdata <= rd_data;
        s_axi_rresp <= rd_err ? 2'b10 : 2'b00;
      end
    end
  end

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

  wire public_key_confirm = cfg_op == 0 && (command == CONFIRM || command == CHECK);
  wire auth_check = cfg_op == 1 && (command == CONFIRM || command == CHECK);
  wire [1:0] bound_sk_mode = slot_sk_mode[job_slot*2+:2];
  wire [1:0] sk_mode = cfg_op == 0 ? bound_sk_mode : cfg_op[1:0];
  wire [63:0] current_binding;
  wire handle_allocated, peer_key_valid;
  wire binding_reused, dhkey_valid, ltk_valid, peer_verified, sk_valid;
  wire vault_busy, vault_done;
  wire scope_live = slot_bound[job_slot] && current_binding != 0 && !slot_revoking[job_slot];
  wire handle_matches = handle_allocated && cfg_handle == vault_handle && scope_live;
  wire [47:0] confirm_mask = public_key_confirm ?
      (command == CHECK ? 48'hff00ffffffff : 48'h0f00ffffffff) :
      (command == CHECK ? 48'h00000003ffff : 48'h000000003fff);

  reg [7:0] dispatch_code;
  always @* begin
    dispatch_code = OK;
    if (cfg_tag == 0) dispatch_code = BAD_PARAM;
    else begin
      case (command)
        LOAD_DHKEY: dispatch_code = DISABLED;
        CONFIRM, CHECK:
        if (cfg_op == 2) dispatch_code = DISABLED;
        else if ((!public_key_confirm && !auth_check) || written != confirm_mask ||
                 cfg_length != (public_key_confirm ? (command == CHECK ? 160 : 144) :
                                     (command == CHECK ? 69 : 53)))
          dispatch_code = BAD_PARAM;
        else if (!handle_matches) dispatch_code = BAD_BINDING;
        else if (auth_check && !ltk_valid) dispatch_code = BAD_STATE;
        DERIVE_LTK:
        if (cfg_op != 0 || cfg_length != 44 || written != 48'h0000000007ff)
          dispatch_code = BAD_PARAM;
        else if (!handle_matches) dispatch_code = BAD_BINDING;
        else if (!dhkey_valid) dispatch_code = BAD_STATE;
        DERIVE_SK:
        if (cfg_op > 2 || cfg_length != 28 || written != 48'h00000000007f)
          dispatch_code = BAD_PARAM;
        else if (!handle_matches) dispatch_code = BAD_BINDING;
        else if (!ltk_valid || !peer_verified || sk_valid || bound_sk_mode == 3 || sk_mode != bound_sk_mode)
          dispatch_code = BAD_STATE;
        REVOKE:
        if (cfg_op != 0 || cfg_length != 0 || written != 0) dispatch_code = BAD_PARAM;
        else if (!handle_matches) dispatch_code = BAD_BINDING;
        SCRUB_ALL:
        if (cfg_op != 0 || cfg_length != 0 || written != 0 || cfg_handle != 0 || job_slot != 0)
          dispatch_code = BAD_PARAM;
        KEYGEN:
        if (cfg_op != 0 || cfg_length != 0 || written != 0) dispatch_code = BAD_PARAM;
        else if (!scope_live || cfg_handle != 0) dispatch_code = BAD_BINDING;
        else if (handle_allocated || binding_reused || handle_counter == 0)
          dispatch_code = BAD_STATE;
        ECDH:
        if (cfg_op != 0 || cfg_length != 64 || written != 48'h00000000ffff)
          dispatch_code = BAD_PARAM;
        else if (!handle_matches) dispatch_code = BAD_BINDING;
        else if (dhkey_valid || ltk_valid) dispatch_code = BAD_STATE;
        default: dispatch_code = BAD_PARAM;
      endcase
    end
  end

  // One synchronous, write-only-to-AXI staging memory. Acknowledge only
  // after physical overwrite of the staging words, even on command errors.
  (* ram_style = "block" *) reg [31:0] staging_words[0:47];
  reg [31:0] stage_data;
  reg [5:0] stage_index;
  reg stage_read;
  wire clean_stage = (state == CLEAN_STAGE || revoking) && !stage_clean;
  wire [5:0] stage_address = clean_stage ? clean_index : stage_write ? write_address : stage_index;
  always @(posedge clk) begin
    if (resetn && (clean_stage || stage_write))
      staging_words[stage_address] <= clean_stage ? 32'b0 : w_data;
    if (!resetn || revoking || state == CLEAN_STAGE || restart_clear) stage_data <= 0;
    else if (stage_read) stage_data <= staging_words[stage_address];
  end

  // KDF data is streamed by byte from the staging BRAM. The pairing context is
  // stored independently of the authentication message, then checked before use.
  reg [7:0] byte_index;
  reg mac_written, differs;
  reg [127:0] work_key, work_result;
  reg [63:0] work_iv;
  wire [7:0] message_length = public_key_confirm ? 8'd128 : auth_check ? 8'd53 :
      command == DERIVE_LTK ? 8'd46 : 8'd16;
  wire [2:0] kdf_op = command == DERIVE_SK ? 3'd3 + {1'b0, sk_mode} : 3'd1;
  wire [7:0] ltk_index = byte_index - 8'd2;
  wire [7:0] skd_index = byte_index + (byte_index < 8 ? 8'd4 : 8'd8);
  wire [7:0] message_index = command == DERIVE_LTK ? ltk_index :
      command == DERIVE_SK ? skd_index : byte_index;
  wire [7:0] expected_index = public_key_confirm ? byte_index : byte_index + 8'd53;
  wire use_responder_nonce = (command == CHECK) == slot_local_first[job_slot];
  wire [7:0] context_index = byte_index < 16 ?
      byte_index + (use_responder_nonce ? 8'd16 : 8'd0) : byte_index - 8'd9;
  wire [1:0] stage_byte_index = revoking ? 2'b0 :
      state == EXPECT_COMPARE ? expected_index[1:0] :
      state == AUTH_CTX_CHECK ? byte_index[1:0] : message_index[1:0];
  wire [7:0] stage_byte = stage_data[{stage_byte_index, 3'b0}+:8];
  wire [7:0] kdf_byte = command != DERIVE_LTK || byte_index >= 2 ? stage_byte :
      byte_index == 0 ? 8'h6b : mac_written ? 8'h6c : 8'h64;
  wire [7:0] expected_byte = work_result[127-{byte_index[3:0], 3'b0}-:8];
  wire unequal = stage_byte != expected_byte;
  reg [7:0] context_byte;
  always @* begin
    case (byte_index)
      32: context_byte = 3;
      33: context_byte = stage_byte;  // peer_io is a public pairing input.
      34: context_byte = 1;
      35, 36, 37, 38: context_byte = 2;
      default:
      context_byte = byte_index < 16 || byte_index >= 41 ?
          vault_data[{context_index[1:0], 3'b0}+:8] : 8'b0;
    endcase
  end

  always @* begin
    stage_read = 1;
    case (state)
      CONFIRM_KEY_FETCH: stage_index = {1'b0, byte_index[4:0]};
      ECDH_WAIT: begin
        stage_index = {2'b0, ecdh_input_index};
        stage_read  = ecdh_read_peer;
      end
      PEER_SAVE_FETCH:   stage_index = {2'b0, word_index};

      KEY_FETCH: stage_index = STAGE_NONCE + {2'b0, word_index};
      AUTH_TAIL_FETCH: stage_index = command == CHECK ? 6'd17 : 6'd13;
      AUTH_CTX_FETCH: stage_index = byte_index[7:2];
      MSG_FETCH: stage_index = message_index[7:2];
      SAVE_CTX_FETCH: stage_index = {2'b0, word_index};
      IV_FETCH: stage_index = word_index == 0 ? 6'd0 : word_index == 1 ? 6'd3 : 6'd6;
      EXPECT_FETCH:
      stage_index = expected_index[7:2] + (public_key_confirm ? STAGE_EXPECTED : 6'd0);
      default: begin
        stage_index = 0;
        stage_read  = 0;
      end
    endcase
  end

  wire confirm_local = slot_local_first[job_slot] != byte_index[4];
  wire confirm_key_mismatch = (confirm_local || peer_key_valid) && stage_data != vault_public_data;
  wire xy_write_local = state == ECDH_WAIT && command == KEYGEN && ecdh_write_result;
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
          vault_write = command == ECDH;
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
        vault_index = (command == DERIVE_LTK ? VAULT_DH : auth_check ? VAULT_MAC : VAULT_LTK) +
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
      .set_dhkey(job_live && state == ECDH_WAIT && ecdh_done && command == ECDH &&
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
      .public_read((xy_confirm_read || (public_read && s_axi_arvalid && s_axi_arready)) && job_live),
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
      .keygen(command == KEYGEN),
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

  // No block is interrupted. The current owner receives its answer while
  // the next owner can launch at the same ready boundary. The reservation
  // must cover the longest nonpreemptible operation, including AES scrub.
  localparam [1:0] AES_IDLE = 0, AES_CCM = 1, AES_KDF = 2, AES_DRBG = 3;
  localparam [7:0] AES_SCRUB_CLOCKS = 196;
  reg [1:0] aes_owner;
  reg aes_scrubbing, ccm_clear_done, ccm_scrub_owned;
  reg [7:0] aes_scrub_count;
  wire aes_available = aes_ready && (aes_owner == AES_IDLE || aes_result_valid);
  // CCM may drain an already accepted frame during global revocation.
  wire can_launch = resetn && aes_available && !aes_scrubbing && !ccm_aes_clear;
  wire background = can_launch && !global_clear && !new_stop && !revoking &&
      !ccm_aes_req && !ccm_reserve;
  assign ccm_aes_grant = can_launch && ccm_aes_req;
  assign kdf_grant = background && kdf_req;
  assign drbg_grant = background && !kdf_req && drbg_req;
  assign ccm_aes_result_valid = resetn && aes_owner == AES_CCM && aes_result_valid;
  assign ccm_aes_result = ccm_aes_result_valid ? aes_result : 128'b0;
  assign kdf_aes_result_valid = resetn && aes_owner == AES_KDF && aes_result_valid;
  assign drbg_aes_result_valid = resetn && aes_owner == AES_DRBG && aes_result_valid;
  assign aes_next = ccm_aes_grant || kdf_grant || drbg_grant;
  assign aes_reset_n = resetn && !aes_scrubbing;
  wire ccm_scrub_start = resetn && ccm_aes_clear && !ccm_clear_done &&
      aes_available && !aes_scrubbing;
  assign ccm_aes_cleared = ccm_aes_clear && ccm_clear_done;
  assign ccm_aes_idle = can_launch;
  wire aes_scrub_start = state == REVOKE_WIPE && !aes_cleared && !aes_scrubbing &&
      !restart_clear && aes_available && kdf_scrub_done &&
      (ccm_scrub_start || (!ccm_aes_req && !ccm_reserve));
  wire aes_scrub_finish = aes_scrubbing && aes_scrub_count == AES_SCRUB_CLOCKS - 1;

  // Capture at the shared AES accept edge. The byte core consumes its first
  // byte on the next edge, so arbitration and block latency stay the same.
  // Each control can be replicated across the eight 32-bit input lanes.
  // The common acceptance edge and synchronous scrub still cover every bit.
  (* max_fanout = 32 *) wire clear_aes_inputs;
  assign clear_aes_inputs = !resetn || aes_scrub_start || ccm_scrub_start ||
      (aes_result_valid && !aes_next);
  always @(posedge clk) begin
    if (clear_aes_inputs) begin
      aes_key   <= 0;
      aes_block <= 0;
    end else if (aes_next) begin
      aes_key   <= ccm_aes_req ? ccm_aes_key : kdf_req ? kdf_key : drbg_key;
      aes_block <= ccm_aes_req ? ccm_aes_block : kdf_req ? kdf_block : drbg_block;
    end
  end

  always @(posedge clk) begin
    if (!resetn) begin
      aes_owner <= AES_IDLE;
      aes_scrubbing <= 0;
      aes_scrub_count <= 0;
      ccm_clear_done <= 0;
      ccm_scrub_owned <= 0;
    end else begin
      if (!ccm_aes_clear) ccm_clear_done <= 0;
      if (aes_scrub_finish && ccm_scrub_owned) ccm_clear_done <= 1;
      if (ccm_aes_grant) aes_owner <= AES_CCM;
      else if (kdf_grant) aes_owner <= AES_KDF;
      else if (drbg_grant) aes_owner <= AES_DRBG;
      else if (aes_result_valid) aes_owner <= AES_IDLE;

      if (aes_scrub_start || ccm_scrub_start) begin
        ccm_scrub_owned <= ccm_scrub_start;
        aes_scrubbing   <= 1;
        aes_scrub_count <= 0;
      end else if (aes_scrubbing) begin
        if (aes_scrub_finish) aes_scrubbing <= 0;
        else aes_scrub_count <= aes_scrub_count + 1'b1;
      end
    end
  end

  // Only the local KDF phase drives the wide scratch result. Live binding
  // still fences commit and vault access in the current cycle. If a KDF
  // result coincides with cancellation, REVOKE_DRAIN clears this private
  // scratch on its first edge before the erase operation can finish.
  always @(posedge clk) begin
    if (!resetn || state == CLEAN_STAGE || revoking || (state == SAVE_KEY && word_index == 3))
      work_result <= 0;
    else if (state == KDF_RESULT && kdf_result_valid && command != CONFIRM)
      work_result <= command == DERIVE_SK && sk_mode != 1 ? swap_block(kdf_result) : kdf_result;
  end

  wire explicit_revoke = state == DISPATCH && dispatch_code == OK && command == REVOKE;
  wire explicit_clear = state == DISPATCH && dispatch_code == OK && command == SCRUB_ALL;
  wire idle_loss = state == IDLE && (|binding_fence);
  wire auth_failed = state == EXPECT_COMPARE && byte_index == 15 && (differs || unequal);
  wire engine_failed = (kdf_reject && job_pending && !revoking) ||
      (state == ECDH_WAIT && ecdh_done && ecdh_invalid_priv) ||
      (entropy_error && command == KEYGEN && job_pending && !revoking &&
       state != DISPATCH && state != CLEAN_STAGE && state != FINISH) ||
      (state == DRBG_WAIT && drbg_done && !drbg_valid && !drbg_reseed_required);
  wire restart_revoke = restart_clear || explicit_clear || explicit_revoke || idle_loss ||
      lost_job || auth_failed || engine_failed;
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
  wire capture_public = state == KDF_RESULT && kdf_result_valid &&
      command == CONFIRM && !restart_revoke;
  always @(posedge clk) begin
    if (clear_public) public_result <= 0;
    else if (capture_public) public_result <= kdf_result;
  end

  always @(posedge clk) begin
    if (!resetn) begin
      state <= REVOKE_DRAIN;
      cfg_slot <= 0;
      cfg_handle <= 0;
      cfg_op <= 0;
      cfg_tag <= 0;
      cfg_length <= 0;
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
      written <= 0;
      stage_clean <= 0;
      clean_index <= 0;
      global_clear <= 1;
      revoke_slot <= 0;
      stop_seen <= 0;
      stop_pending <= 0;
      stop_done <= 0;
      data_drained <= 0;
      data_cleared <= 0;
      aes_cleared <= 0;
      aes_scrub_owned <= 0;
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

      if (stage_write) begin
        written[write_address] <= 1;
        stage_clean <= 0;
      end
      if (state == DISPATCH || revoking || restart_clear) written <= 0;
      if (clean_stage) begin
        if (clean_index == STAGE_LAST) begin
          stage_clean <= 1;
          clean_index <= 0;
        end else clean_index <= clean_index + 1'b1;
      end

      if (write_ok) begin
        case (aw_addr)
          SEC_SLOT: cfg_slot <= w_data[2:0];
          SEC_HANDLE_LO: cfg_handle[31:0] <= w_data;
          SEC_HANDLE_HI: cfg_handle[63:32] <= w_data;
          SEC_OP: cfg_op <= w_data;
          SEC_TAG: cfg_tag <= w_data;
          SEC_LENGTH: cfg_length <= w_data;
          default: ;
        endcase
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
      if (aes_scrub_start) aes_scrub_owned <= 1;
      if (aes_scrub_finish && aes_scrub_owned) aes_cleared <= 1;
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
        aes_cleared <= 0;
        aes_scrub_owned <= 0;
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
            if (dispatch_code != OK) state <= CLEAN_STAGE;
            else if (command == KEYGEN) begin
              keygen_binding <= current_binding;
              state <= KEYGEN_ALLOCATE;
            end else if (command == ECDH) state <= ECDH_START;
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
            end else if (command == KEYGEN) begin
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
            case (command)
              CONFIRM: begin
                result_length <= 16;
                state <= CLEAN_STAGE;
              end
              CHECK: begin
                differs <= 0;
                state   <= EXPECT_FETCH;
              end
              default: begin
                state <= command == DERIVE_SK ? IV_FETCH : SAVE_KEY;
              end
            endcase
            if (command != DERIVE_LTK || mac_written) work_key <= 0;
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
