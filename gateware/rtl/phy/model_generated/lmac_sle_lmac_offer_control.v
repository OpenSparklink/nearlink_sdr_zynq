// SPDX-License-Identifier: AGPL-3.0-only
// Sequence LMAC offer reservation, sealing and preparation.

`timescale 1 ns / 1 ns

module lmac_sle_lmac_offer_control (
    clk,
    reset,
    clk_enable,
    request,
    preparing,
    known,
    empty,
    accepted,
    rejected,
    cancel,
    ce_out,
    reserve,
    seal,
    prepare,
    complete,
    failed
);


  input clk;
  input reset;
  input clk_enable;
  input request;
  input preparing;
  input known;
  input empty;
  input accepted;
  input rejected;
  input cancel;
  output ce_out;
  output reserve;
  output seal;
  output prepare;
  output complete;
  output failed;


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

  lmac_Transition u_Transition (
      .state(State_out1),  // uint8
      .request(request),
      .preparing(preparing),
      .known(known),
      .empty(empty),
      .accepted(accepted),
      .rejected(rejected),
      .cancel(cancel),
      .next(next),  // uint8
      .reserve(reserve),
      .seal(seal),
      .prepare(prepare),
      .complete(complete),
      .failed(failed)
  );

  assign ce_out = clk_enable;

endmodule  // lmac_sle_lmac_offer_control
