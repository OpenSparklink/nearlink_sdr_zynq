// SPDX-License-Identifier: AGPL-3.0-only
// Block arbiter shared by the data plane and the two background engines.
module sle_sec_aes_arbiter (
    input wire clk,
    input wire resetn,
    input wire background_blocked,
    input wire wipe_req,
    input wire restart_revoke,
    output reg aes_cleared,
    input wire kdf_req,
    input wire drbg_req,
    input wire [127:0] kdf_key,
    input wire [127:0] kdf_block,
    input wire [127:0] drbg_key,
    input wire [127:0] drbg_block,
    output wire kdf_grant,
    output wire drbg_grant,
    output wire kdf_aes_result_valid,
    output wire drbg_aes_result_valid,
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
    input wire aes_result_valid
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
  wire background = can_launch && !background_blocked && !ccm_aes_req && !ccm_reserve;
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
  wire aes_scrub_start = wipe_req && !aes_cleared && !aes_scrubbing && aes_available &&
      (ccm_scrub_start || (!ccm_aes_req && !ccm_reserve));
  wire aes_scrub_finish = aes_scrubbing && aes_scrub_count == AES_SCRUB_CLOCKS - 1;

  // A STOP that broadens a pending revoke needs its own completion.
  reg aes_scrub_owned;
  always @(posedge clk) begin
    if (!resetn || restart_revoke) begin
      aes_scrub_owned <= 0;
      aes_cleared <= 0;
    end else begin
      if (aes_scrub_start) aes_scrub_owned <= 1;
      if (aes_scrub_finish && aes_scrub_owned) aes_cleared <= 1;
    end
  end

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
endmodule
