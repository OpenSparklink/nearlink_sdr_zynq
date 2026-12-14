// SPDX-License-Identifier: AGPL-3.0-only
// Serialize coordinator-unused and formatter-result retirement on l_clk.
// Each caller may enqueue one mask with its ready, retaining EVENT identity
// through its routed done. Full binding must remain held by the caller; this
// arbiter neither invents an epoch/token nor merges unrelated requests.
module sle_io_retire (
    input wire clk,
    resetn,
    input wire [1:0] coordinator_request,
    result_request,
    output wire coordinator_ready,
    result_ready,
    output reg coordinator_done,
    result_done,
    output reg [1:0] coordinator_code,
    result_code,
    output reg [1:0] request,
    input wire ready,
    done,
    input wire [1:0] code,
    output wire idle
);
  reg [1:0] coordinator_pending, result_pending;
  reg busy, owner;
  assign coordinator_ready = resetn && !(|coordinator_pending) && !(busy && !owner);
  assign result_ready = resetn && !(|result_pending) && !(busy && owner);
  assign idle=resetn && !busy && !(|coordinator_pending) && !(|result_pending) &&
        !(|request) && !(|coordinator_request) && !(|result_request);
  always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
      coordinator_pending <= 0;
      result_pending <= 0;
      busy <= 0;
      owner <= 0;
      coordinator_done <= 0;
      result_done <= 0;
      coordinator_code <= 0;
      result_code <= 0;
      request <= 0;
    end else begin
      request <= 0;
      coordinator_done <= 0;
      result_done <= 0;
      if (coordinator_ready && |coordinator_request) coordinator_pending <= coordinator_request;
      if (result_ready && |result_request) result_pending <= result_request;
      if (busy) begin
        if (done) begin
          busy <= 0;
          if (owner) begin
            result_code <= code;
            result_done <= 1;
          end else begin
            coordinator_code <= code;
            coordinator_done <= 1;
          end
        end
      end else if (ready && (|coordinator_pending || |result_pending)) begin
        owner <= !(|coordinator_pending);
        busy  <= 1;
        if (|coordinator_pending) begin
          request <= coordinator_pending;
          coordinator_pending <= 0;
        end else begin
          request <= result_pending;
          result_pending <= 0;
        end
      end
    end
  end
endmodule
