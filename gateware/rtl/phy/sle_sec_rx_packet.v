// SPDX-License-Identifier: AGPL-3.0-only
// CRC-qualified immutable LMAC queue -> shared CCM client0 -> authenticated
// private copy. Same clock as the actual RX/TX owner. The owner supplies its
// accepted operation counter (including the previous counter for duplicates).
// Input is a held complete selected frame, not an unbackpressurable lane tap.
// Publication and ACK remain with that owner after actual private RAM writes.
module sle_sec_rx_packet #(
    parameter integer ID_WIDTH = 64
) (
    input wire clk,
    reset,
    cancel,
    input wire job_valid,
    input wire [ID_WIDTH-1:0] job_id,
    connection,
    input wire [10:0] wire_length,
    input wire [38:0] operation_counter,
    input wire [127:0] key,
    input wire [63:0] iv,
    input wire direction,
    output wire idle,
    output reg fault,
    input wire wire_valid,
    output wire wire_ready,
    input wire [7:0] wire_data,
    output wire auth_valid,
    input wire auth_ready,
    output wire [1:0] auth_status,
    output wire plain_valid,
    plain_last,
    input wire plain_ready,
    output wire [7:0] plain_data,
    output reg [10:0] plain_index,
    input wire owner_done,
    output wire lease_request,
    lease_release,
    lease_settled,
    output wire [ID_WIDTH-1:0] lease_context,
    input wire granted,
    ccm_quiescent,
    output wire ccm_load,
    ccm_start,
    ccm_finish,
    ccm_in_valid,
    output wire ccm_cancel,
    ccm_consume,
    ccm_out_ready,
    output wire [10:0] ccm_length,
    output wire [ID_WIDTH-1:0] ccm_id,
    output wire [127:0] ccm_key,
    output wire [103:0] ccm_nonce,
    output wire [31:0] ccm_tag,
    output wire [7:0] ccm_in_data,
    input wire ccm_load_ready,
    ccm_start_ready,
    ccm_finish_ready,
    ccm_in_ready,
    input wire ccm_reject,
    ccm_result_valid,
    ccm_out_valid,
    ccm_out_last,
    input wire [1:0] ccm_status,
    input wire [ID_WIDTH-1:0] ccm_result_id,
    input wire [10:0] ccm_result_length,
    input wire [7:0] ccm_out_data
);
  reg [ID_WIDTH-1:0] id_hold;
  reg [10:0] length_hold, wire_count;
  reg [31:0] tag_hold;
  reg cancel_q;
  wire [15:0] action;
  wire busy = action[11];
  wire aborted = cancel || fault;
  wire cancel_edge = busy && aborted && !cancel_q;
  wire final_wire = wire_valid && wire_ready && wire_count + 1'b1 == length_hold;
  wire payload = wire_count < length_hold - 11'd4;
  wire result_exact = ccm_result_id == id_hold && ccm_result_length == length_hold - 11'd4;
  assign idle = !busy && !granted;
  assign auth_status = result_exact ? ccm_status : 2'd2;
  rx_auth_sle_rx_auth_control control (
      .clk(clk),
      .reset(reset),
      .clk_enable(1'b1),
      .request(job_valid),
      .granted(granted),
      .load_ready(ccm_load_ready),
      .start_ready(ccm_start_ready),
      .last_wire(final_wire),
      .finish_ready(ccm_finish_ready),
      .result_valid(ccm_result_valid),
      .auth_ready(auth_ready),
      .auth_ok(auth_status == 0),
      .last_plain(plain_valid && plain_ready && plain_last),
      .owner_done(owner_done),
      .quiet(ccm_quiescent),
      .abort(aborted),
      .action(action),
      .ce_out()
  );
  assign lease_request = action[0] && !aborted;
  assign lease_release = action[10] && granted && ccm_quiescent;
  assign lease_settled = action[10];
  assign lease_context = connection;
  assign ccm_load = action[1] && !aborted;
  assign ccm_start = action[2] && !aborted;
  assign wire_ready = action[3] && !aborted && (!payload || ccm_in_ready);
  assign ccm_in_valid = wire_valid && wire_ready && payload;
  assign ccm_in_data = wire_data;
  assign ccm_finish = action[4] && !aborted;
  assign ccm_cancel = cancel_edge;
  assign ccm_consume = action[9] && ccm_result_valid;
  assign ccm_length = length_hold - 11'd4;
  assign ccm_id = id_hold;
  assign ccm_key = key;
  assign ccm_nonce = {
    operation_counter[7:0],
    operation_counter[15:8],
    operation_counter[23:16],
    operation_counter[31:24],
    direction,
    operation_counter[38:32],
    iv
  };
  assign ccm_tag = tag_hold;
  assign auth_valid = action[6] && ccm_result_valid && !aborted;
  assign plain_valid = action[7] && ccm_out_valid && auth_status == 0 && !aborted;
  assign plain_last = ccm_out_last;
  assign plain_data = plain_valid ? ccm_out_data : 8'd0;
  assign ccm_out_ready = action[7] && plain_ready && !aborted;
  always @(posedge clk) begin
    if (reset) begin
      id_hold <= 0;
      length_hold <= 0;
      wire_count <= 0;
      plain_index <= 0;
      tag_hold <= 0;
      cancel_q <= 0;
      fault <= 0;
    end else begin
      cancel_q <= busy && aborted;
      if (job_valid && idle) begin
        id_hold <= job_id;
        length_hold <= wire_length;
        wire_count <= 0;
        plain_index <= 0;
        tag_hold <= 0;
      end
      if (wire_valid && wire_ready) begin
        wire_count <= wire_count + 1'b1;
        if (!payload) tag_hold <= {tag_hold[23:0], wire_data};
      end
      if (plain_valid && plain_ready) plain_index <= plain_index + 1'b1;
      if (busy && ccm_reject) fault <= 1;
      if (action[10]) tag_hold <= 0;
    end
  end
endmodule
