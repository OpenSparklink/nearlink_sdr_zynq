// SPDX-License-Identifier: AGPL-3.0-only
// SLE pairing/session symmetric operations on a shared AES-128 block service.
// CMAC_REV accepts the serialized confirm, kl/kd and peer-check messages from
// software/host/sm/pair.rs. For SK derivation, key is the LTK and the 16 stream
// bytes are the assembled SKD. The output is sk.0 before cipher.key byte order
// selection in pair.rs. General ECB and raw CMAC use ordinary AES byte order.
module sle_sec_kdf (
    input wire clk,
    input wire rst,
    input wire start,
    output wire ready,
    output wire reject,
    input wire [2:0] operation,
    input wire [127:0] key,
    input wire [7:0] length,
    input wire in_valid,
    output wire in_ready,
    input wire [7:0] in_data,
    output wire result_valid,
    input wire result_ready,
    output wire [127:0] result,
    input wire abort,
    input wire scrub_req,
    output wire scrub_done,
    output wire aes_req,
    input wire aes_grant,
    output wire [127:0] aes_key,
    output wire [127:0] aes_block,
    input wire [127:0] aes_result,
    input wire aes_result_valid
);
  localparam [2:0] OP_CMAC_RAW = 3'd0, OP_CMAC_REV = 3'd1, OP_AES_ECB = 3'd2,
      OP_DERIVE_SK_CMAC_REV = 3'd3, OP_DERIVE_SK_CMAC_RAW = 3'd4, OP_DERIVE_SK_ECB = 3'd5;

  wire general_cmac = operation == OP_CMAC_RAW || operation == OP_CMAC_REV;
  wire fixed_block = operation == OP_AES_ECB || operation == OP_DERIVE_SK_CMAC_REV ||
      operation == OP_DERIVE_SK_CMAC_RAW || operation == OP_DERIVE_SK_ECB;
  wire valid_operation = general_cmac || (fixed_block && length == 8'd16);
  wire reverse_io = operation == OP_CMAC_REV || operation == OP_DERIVE_SK_CMAC_REV ||
      operation == OP_DERIVE_SK_ECB;
  wire aes_ecb = operation == OP_AES_ECB || operation == OP_DERIVE_SK_ECB;
  wire cmac_reject;
  reg op_reject;

  always @(posedge clk) op_reject <= ready && start && !valid_operation;
  assign reject = op_reject || cmac_reject;

  sle_sec_cmac cmac (
      .clk(clk),
      .rst(rst),
      .start(start && valid_operation),
      .ready(ready),
      .reject(cmac_reject),
      .reverse_io(reverse_io),
      .aes_ecb(aes_ecb),
      .key(key),
      .length(length),
      .in_valid(in_valid),
      .in_ready(in_ready),
      .in_data(in_data),
      .result_valid(result_valid),
      .result_ready(result_ready),
      .result(result),
      .abort(abort),
      .scrub_req(scrub_req),
      .scrub_done(scrub_done),
      .aes_req(aes_req),
      .aes_grant(aes_grant),
      .aes_key(aes_key),
      .aes_block(aes_block),
      .aes_result(aes_result),
      .aes_result_valid(aes_result_valid)
  );
endmodule
