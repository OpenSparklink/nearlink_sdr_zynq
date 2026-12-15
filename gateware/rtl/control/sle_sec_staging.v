// SPDX-License-Identifier: AGPL-3.0-only
// Single-port synchronous staging RAM and pairing/KDF stream selection.
// The controller supplies mutually exclusive fetch strobes and advances
// indices only after the corresponding consumer takes the registered word.
module sle_sec_staging (
    input wire clk,
    input wire resetn,
    input wire stage_write,
    input wire [5:0] write_address,
    input wire [31:0] w_data,
    input wire clear_mask,
    input wire erase,
    input wire restart_clear,
    input wire revoking,
    output reg [47:0] written,
    output reg stage_clean,
    output reg [31:0] stage_data,

    input wire confirm_key_fetch,
    input wire ecdh_wait,
    input wire peer_save_fetch,
    input wire key_fetch,
    input wire auth_tail_fetch,
    input wire auth_ctx_fetch,
    input wire msg_fetch,
    input wire save_ctx_fetch,
    input wire iv_fetch,
    input wire expect_fetch,
    input wire expect_compare,
    input wire auth_ctx_check,
    input wire [3:0] word_index,
    input wire [3:0] ecdh_input_index,
    input wire ecdh_read_peer,
    input wire [7:0] byte_index,
    input wire public_key_confirm,
    input wire auth_check,
    input wire is_check,
    input wire derive_ltk,
    input wire derive_sk,
    input wire [1:0] sk_mode,
    input wire mac_written,
    input wire local_first,
    input wire [31:0] vault_data,
    output wire [7:0] context_index,
    output wire [7:0] message_length,
    output wire [7:0] stage_byte,
    output wire [7:0] kdf_byte,
    output wire [2:0] kdf_op,
    output reg [7:0] context_byte
);
  localparam [5:0] STAGE_NONCE = 40, STAGE_EXPECTED = 44, STAGE_LAST = 47;
  reg [5:0] clean_index;
  // One synchronous, write-only-to-AXI staging memory. Acknowledge only
  // after physical overwrite of the staging words, even on command errors.
  (* ram_style = "block" *) reg [31:0] staging_words[0:47];
  reg [5:0] stage_index;
  reg stage_read;
  wire clean_stage = (erase || revoking) && !stage_clean;
  wire [5:0] stage_address = clean_stage ? clean_index : stage_write ? write_address : stage_index;
  always @(posedge clk) begin
    if (resetn && (clean_stage || stage_write))
      staging_words[stage_address] <= clean_stage ? 32'b0 : w_data;
    if (!resetn || revoking || erase || restart_clear) stage_data <= 0;
    else if (stage_read) stage_data <= staging_words[stage_address];
  end

  always @(posedge clk) begin
    if (!resetn) begin
      written <= 0;
      stage_clean <= 0;
      clean_index <= 0;
    end else begin
      if (stage_write) begin
        written[write_address] <= 1;
        stage_clean <= 0;
      end
      if (clear_mask || revoking || restart_clear) written <= 0;
      if (clean_stage) begin
        if (clean_index == STAGE_LAST) begin
          stage_clean <= 1;
          clean_index <= 0;
        end else clean_index <= clean_index + 1'b1;
      end
    end
  end

  // KDF data is streamed by byte from the staging BRAM. The pairing context is
  // stored independently of the authentication message, then checked before use.
  assign message_length = public_key_confirm ? 8'd128 : auth_check ? 8'd53 :
      derive_ltk ? 8'd46 : 8'd16;
  assign kdf_op = derive_sk ? 3'd3 + {1'b0, sk_mode} : 3'd1;
  wire [7:0] ltk_index = byte_index - 8'd2;
  wire [7:0] skd_index = byte_index + (byte_index < 8 ? 8'd4 : 8'd8);
  wire [7:0] message_index = derive_ltk ? ltk_index : derive_sk ? skd_index : byte_index;
  wire [7:0] expected_index = public_key_confirm ? byte_index : byte_index + 8'd53;
  wire use_responder_nonce = is_check == local_first;
  assign context_index = byte_index < 16 ?
      byte_index + (use_responder_nonce ? 8'd16 : 8'd0) : byte_index - 8'd9;
  wire [1:0] stage_byte_index = revoking ? 2'b0 :
      expect_compare ? expected_index[1:0] :
      auth_ctx_check ? byte_index[1:0] : message_index[1:0];
  assign stage_byte = stage_data[{stage_byte_index, 3'b0}+:8];
  assign kdf_byte = !derive_ltk || byte_index >= 2 ? stage_byte :
      byte_index == 0 ? 8'h6b : mac_written ? 8'h6c : 8'h64;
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
    case (1'b1)
      confirm_key_fetch: stage_index = {1'b0, byte_index[4:0]};
      ecdh_wait: begin
        stage_index = {2'b0, ecdh_input_index};
        stage_read  = ecdh_read_peer;
      end
      peer_save_fetch:   stage_index = {2'b0, word_index};

      key_fetch: stage_index = STAGE_NONCE + {2'b0, word_index};
      auth_tail_fetch: stage_index = is_check ? 6'd17 : 6'd13;
      auth_ctx_fetch: stage_index = byte_index[7:2];
      msg_fetch: stage_index = message_index[7:2];
      save_ctx_fetch: stage_index = {2'b0, word_index};
      iv_fetch: stage_index = word_index == 0 ? 6'd0 : word_index == 1 ? 6'd3 : 6'd6;
      expect_fetch:
      stage_index = expected_index[7:2] + (public_key_confirm ? STAGE_EXPECTED : 6'd0);
      default: begin
        stage_index = 0;
        stage_read  = 0;
      end
    endcase
  end
endmodule
