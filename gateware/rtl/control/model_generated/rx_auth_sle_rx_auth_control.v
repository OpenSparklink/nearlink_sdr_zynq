// SPDX-License-Identifier: AGPL-3.0-only
// Sequence RX authentication and the release of verified plaintext.

`timescale 1 ns / 1 ns

module rx_auth_sle_rx_auth_control (
    clk,
    reset,
    clk_enable,
    request,
    granted,
    load_ready,
    start_ready,
    last_wire,
    finish_ready,
    result_valid,
    auth_ready,
    auth_ok,
    last_plain,
    owner_done,
    quiet,
    abort,
    ce_out,
    action
);


  input clk;
  input reset;
  input clk_enable;
  input request;
  input granted;
  input load_ready;
  input start_ready;
  input last_wire;
  input finish_ready;
  input result_valid;
  input auth_ready;
  input auth_ok;
  input last_plain;
  input owner_done;
  input quiet;
  input abort;
  output ce_out;
  output [15:0] action;  // uint16


  wire enb;
  wire [7:0] next;  // uint8
  reg [7:0] State_out1;  // uint8


  assign enb = clk_enable;

  always @(posedge clk) begin : State_process
    if (reset == 1'b1) begin
      State_out1 <= 8'b00000000;
    end else begin
      if (enb) begin
        State_out1 <= next;
      end
    end
  end

  rx_auth_Transition u_Transition (
      .state(State_out1),  // uint8
      .request(request),
      .granted(granted),
      .load_ready(load_ready),
      .start_ready(start_ready),
      .last_wire(last_wire),
      .finish_ready(finish_ready),
      .result_valid(result_valid),
      .auth_ready(auth_ready),
      .auth_ok(auth_ok),
      .last_plain(last_plain),
      .owner_done(owner_done),
      .quiet(quiet),
      .abort(abort),
      .next(next),  // uint8
      .action(action)  // uint16
  );

  assign ce_out = clk_enable;

endmodule  // rx_auth_sle_rx_auth_control
