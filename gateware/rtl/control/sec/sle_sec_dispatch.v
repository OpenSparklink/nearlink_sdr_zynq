// SPDX-License-Identifier: AGPL-3.0-only
// Combinational validation only. The controller samples this in DISPATCH
// and checks scope_live again before allocating a key handle.
module sle_sec_dispatch #(
    parameter [7:0] OK = 0,
    parameter [7:0] BAD_PARAM = 1,
    parameter [7:0] DISABLED = 2,
    parameter [7:0] BAD_BINDING = 3,
    parameter [7:0] BAD_STATE = 4
) (
    input wire [7:0] command,
    input wire [31:0] cfg_tag,
    input wire [31:0] cfg_op,
    input wire [31:0] cfg_length,
    input wire [63:0] cfg_handle,
    input wire [63:0] vault_handle,
    input wire [63:0] handle_counter,
    input wire [63:0] current_binding,
    input wire [2:0] job_slot,
    input wire [47:0] written,
    input wire slot_bound,
    input wire slot_revoking,
    input wire [1:0] bound_sk_mode,
    input wire handle_allocated,
    input wire binding_reused,
    input wire dhkey_valid,
    input wire ltk_valid,
    input wire peer_verified,
    input wire sk_valid,
    output wire is_confirm,
    output wire is_check,
    output wire is_derive_ltk,
    output wire is_derive_sk,
    output wire is_revoke,
    output wire is_scrub_all,
    output wire is_keygen,
    output wire is_ecdh,
    output wire scope_live,
    output wire public_key_confirm,
    output wire auth_check,
    output wire [1:0] sk_mode,
    output reg [7:0] dispatch_code,
    output wire admitted
);
  localparam [7:0] LOAD_DHKEY = 'h01, CONFIRM = 'h02, CHECK = 'h03, DERIVE_LTK = 'h04,
      DERIVE_SK = 'h05, REVOKE = 'h06, SCRUB_ALL = 'h07, KEYGEN = 'h10, ECDH = 'h11;

  assign is_confirm = command == CONFIRM;
  assign is_check = command == CHECK;
  assign is_derive_ltk = command == DERIVE_LTK;
  assign is_derive_sk = command == DERIVE_SK;
  assign is_revoke = command == REVOKE;
  assign is_scrub_all = command == SCRUB_ALL;
  assign is_keygen = command == KEYGEN;
  assign is_ecdh = command == ECDH;
  assign public_key_confirm = cfg_op == 0 && (is_confirm || is_check);
  assign auth_check = cfg_op == 1 && (is_confirm || is_check);
  assign sk_mode = cfg_op == 0 ? bound_sk_mode : cfg_op[1:0];
  assign scope_live = slot_bound && current_binding != 0 && !slot_revoking;
  wire handle_matches = handle_allocated && cfg_handle == vault_handle && scope_live;
  wire [47:0] confirm_mask = public_key_confirm ?
      (is_check ? 48'hff00ffffffff : 48'h0f00ffffffff) :
      (is_check ? 48'h00000003ffff : 48'h000000003fff);

  assign admitted = dispatch_code == OK;
  always @* begin
    dispatch_code = OK;
    if (cfg_tag == 0) dispatch_code = BAD_PARAM;
    else begin
      case (command)
        LOAD_DHKEY: dispatch_code = DISABLED;
        CONFIRM, CHECK:
        if (cfg_op == 2) dispatch_code = DISABLED;
        else if ((!public_key_confirm && !auth_check) || written != confirm_mask ||
                 cfg_length != (public_key_confirm ? (is_check ? 160 : 144) :
                                     (is_check ? 69 : 53)))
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
endmodule
