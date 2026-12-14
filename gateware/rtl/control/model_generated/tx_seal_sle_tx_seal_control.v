// SPDX-License-Identifier: AGPL-3.0-only
// Sequence TX packet reservation, sealing and acknowledgement.

`timescale 1 ns / 1 ns

module tx_seal_sle_tx_seal_control (
    clk,
    reset,
    clk_enable,
    request,
    reserved,
    granted,
    load_ready,
    start_ready,
    last_byte,
    finish_ready,
    sealed,
    quiet,
    cache_idle,
    acknowledge,
    fault,
    ce_out,
    action
);


  input clk;
  input reset;
  input clk_enable;
  input request;
  input reserved;
  input granted;
  input load_ready;
  input start_ready;
  input last_byte;
  input finish_ready;
  input sealed;
  input quiet;
  input cache_idle;
  input acknowledge;
  input fault;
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

  tx_seal_Transition u_Transition (
      .state(State_out1),  // uint8
      .request(request),
      .reserved(reserved),
      .granted(granted),
      .load_ready(load_ready),
      .start_ready(start_ready),
      .last_byte(last_byte),
      .finish_ready(finish_ready),
      .sealed(sealed),
      .quiet(quiet),
      .cache_idle(cache_idle),
      .acknowledge(acknowledge),
      .fault(fault),
      .next(next),  // uint8
      .action(action)  // uint16
  );

  assign ce_out = clk_enable;

endmodule  // tx_seal_sle_tx_seal_control
