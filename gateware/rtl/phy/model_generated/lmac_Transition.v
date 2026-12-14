// SPDX-License-Identifier: AGPL-3.0-only
// Compute the next state and commands for an LMAC transmit offer.

`timescale 1 ns / 1 ns

module lmac_Transition (
    state,
    request,
    preparing,
    known,
    empty,
    accepted,
    rejected,
    cancel,
    next,
    reserve,
    seal,
    prepare,
    complete,
    failed
);


  input [7:0] state;  // uint8
  input request;
  input preparing;
  input known;
  input empty;
  input accepted;
  input rejected;
  input cancel;
  output [7:0] next;  // uint8
  output reserve;
  output seal;
  output prepare;
  output complete;
  output failed;


  reg [7:0] next_1;  // uint8
  reg reserve_1;
  reg seal_1;
  reg prepare_1;
  reg complete_1;
  reg failed_1;


  always @(accepted, cancel, empty, known, preparing, rejected, request, state) begin
    // SPDX-License-Identifier: AGPL-3.0-only
    // LMAC candidate command sequencer. Identity and CDC belong to its RTL adapter;
    // the existing LMAC owner remains the sole authority for SN/NESN and ACKs.
    // The caller holds a command until complete and supplies actual owner verdicts.
    next_1 = state;
    reserve_1 = 1'b0;
    seal_1 = 1'b0;
    prepare_1 = 1'b0;
    complete_1 = 1'b0;
    failed_1 = 1'b0;
    if (cancel) begin
      next_1 = 8'd0;
    end else begin
      case (state)
        8'd0: begin
          if (request) begin
            if (empty) begin
              next_1 = 8'd4;
            end else if (preparing) begin
              if (known) begin
                next_1 = 8'd3;
              end else begin
                next_1 = 8'd5;
              end
            end else if (known) begin
              next_1 = 8'd4;
            end else begin
              next_1 = 8'd1;
            end
          end
        end
        8'd1: begin
          reserve_1 = 1'b1;
          if (rejected) begin
            next_1 = 8'd5;
          end else if (accepted) begin
            next_1 = 8'd2;
          end
        end
        8'd2: begin
          seal_1 = 1'b1;
          if (rejected) begin
            next_1 = 8'd5;
          end else if (accepted) begin
            next_1 = 8'd4;
          end
        end
        8'd3: begin
          prepare_1 = 1'b1;
          if (rejected) begin
            next_1 = 8'd5;
          end else if (accepted) begin
            next_1 = 8'd4;
          end
        end
        8'd4: begin
          complete_1 = 1'b1;
          next_1 = 8'd0;
        end
        default: begin
          complete_1 = 1'b1;
          failed_1 = 1'b1;
          next_1 = 8'd0;
        end
      endcase
    end
  end

  assign next = next_1;

  assign reserve = reserve_1;

  assign seal = seal_1;

  assign prepare = prepare_1;

  assign complete = complete_1;

  assign failed = failed_1;

endmodule  // lmac_Transition
