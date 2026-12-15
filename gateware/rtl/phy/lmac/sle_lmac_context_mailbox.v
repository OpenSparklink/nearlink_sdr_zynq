// SPDX-License-Identifier: AGPL-3.0-only
// One immutable slot/binding in flight. Both ends share a global reset.
// The executor's apply edge updates its active binding and owner/cache banks.
// The producer may reuse the holding register only after the returned ACK.
module sle_lmac_context_mailbox #(
    parameter REGISTER_BINDING_ACK = 0,
    parameter EXPORT_LIVE_SECURITY = 1
) (
    input wire reset,
    control_clk,
    exec_clk,
    // The controller holds fence_request through done and opens admission
    // between visits. A source may finish old jobs while take_closed is high.
    input wire objects_drained,
    fence_request,
    input wire take_drained,
    output wire take_closed,
    take_granted,
    input wire send,
    destroy,
    output wire destroy_pending,
    input wire [2:0] slot,
    input wire [63:0] connection,
    input wire [720:0] security,
    output wire ready,
    output reg done,
    output wire pending,
    output wire [2:0] destination,
    input wire apply,
    cancel_exec,
    binding_matches,
    output reg cancelled,
    output wire [720:0] incoming_security,
    output wire [63:0] incoming_connection,
    output reg bound,
    output reg [63:0] live_connection,
    output reg [720:0] live_security
);
  reg [788:0] hold;
  reg request, ack, busy, cancelled_exec;
  (* ASYNC_REG="TRUE" *) reg [1:0] req_sync, ack_sync;
  (* ASYNC_REG="TRUE" *) reg [1:0] control_release, exec_release;
  always @(posedge control_clk or posedge reset)
    if (reset) control_release <= 0;
    else control_release <= {control_release[0], 1'b1};
  always @(posedge exec_clk or posedge reset)
    if (reset) exec_release <= 0;
    else exec_release <= {exec_release[0], 1'b1};
  wire control_reset = !control_release[1];
  wire exec_reset = !exec_release[1];
  (* ASYNC_REG="TRUE" *) reg [1:0] close_sync, grant_sync;
  reg source_grant, close_request;
  // Complete the return-to-zero phase even if the next fence follows
  // immediately. A grant from the previous binding cannot qualify a new one.
  always @(posedge control_clk or posedge control_reset)
    if (control_reset) close_request <= 0;
    else if (!fence_request) close_request <= 0;
    else if (!grant_sync[1]) close_request <= 1;
  // Take and execution share l_clk and a single reset release.
  always @(posedge exec_clk or posedge exec_reset)
    if (exec_reset) begin
      close_sync   <= 0;
      source_grant <= 0;
    end else begin
      close_sync   <= {close_sync[0], close_request};
      source_grant <= close_sync[1] && take_drained;
    end
  assign take_closed = exec_reset || close_sync[1];
  always @(posedge control_clk or posedge control_reset)
    if (control_reset) grant_sync <= 0;
    else grant_sync <= {grant_sync[0], source_grant};
  assign take_granted = fence_request && close_request && grant_sync[1];
  assign ready = !control_reset && !busy && objects_drained && take_granted;
  reg checking;
  assign incoming_security = hold[720:0];
  assign incoming_connection = hold[784:721];
  assign pending = req_sync[1] != ack && !checking;
  assign destroy_pending = pending && hold[788];
  assign destination = hold[787:785];
  always @(posedge control_clk or posedge control_reset)
    if (control_reset) begin
      request <= 0;
      busy <= 0;
      hold <= 0;
      done <= 0;
      cancelled <= 0;
      ack_sync <= 0;
    end else begin
      ack_sync <= {ack_sync[0], ack};
      done <= busy && ack_sync[1] == request;
      if (send && ready) begin
        hold <= destroy ? {1'b1, 788'd0} : {1'b0, slot, connection, security};
        request <= ~request;
        busy <= 1;
      end else if (busy && ack_sync[1] == request) begin
        cancelled <= cancelled_exec;
        busy <= 0;
        hold <= 0;
      end
    end
  always @(posedge exec_clk or posedge exec_reset)
    if (exec_reset) begin
      req_sync <= 0;
      checking <= 0;
      cancelled_exec <= 0;
      ack <= 0;
      bound <= 0;
      live_connection <= 0;
      live_security <= 0;
    end else begin
      req_sync <= {req_sync[0], request};
      if (checking && binding_matches) begin
        ack <= req_sync[1];
        checking <= 0;
      end
      if (REGISTER_BINDING_ACK && pending && cancel_exec) begin
        ack <= req_sync[1];
        cancelled_exec <= 1;
      end else if (pending && apply) begin
        cancelled_exec <= 0;
        live_connection <= incoming_connection;
        live_security <= EXPORT_LIVE_SECURITY ? incoming_security : 721'd0;
        bound <= !destroy_pending;
        checking <= REGISTER_BINDING_ACK;
        if (!REGISTER_BINDING_ACK) ack <= req_sync[1];
      end
    end
endmodule
