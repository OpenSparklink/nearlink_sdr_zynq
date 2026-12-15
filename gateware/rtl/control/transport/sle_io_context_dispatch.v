// SPDX-License-Identifier: AGPL-3.0-only
// Execute the PS-selected slot after admission closes. The SECURITY bank selects
// first; the old executor keeps its immutable binding until the mailbox applies.
module sle_io_context_dispatch (
    input wire clk,
    reset,
    request,
    input wire [3:0] target,
    input wire objects_drained,
    producer_drained,
    select_ready,
    installed,
    input wire transfer_ready,
    transfer_done,
    clear_done,
    output wire select_valid,
    bind_valid,
    destroy_valid,
    erase_idle,
    complete,
    output reg [2:0] selected
);
  localparam IDLE = 0, SELECT_BANK = 1, BIND = 2, WAIT_ACK = 3, WAIT_CLEAR = 4;
  reg [2:0] state;
  assign select_valid = state == SELECT_BANK && objects_drained && producer_drained;
  assign bind_valid = state == BIND && (target[3] || installed);
  assign destroy_valid = bind_valid && target[3] && transfer_ready;
  assign erase_idle = state != WAIT_ACK && !destroy_valid;
  assign complete = (state==WAIT_ACK && !target[3] && transfer_done) ||
                    (state==WAIT_CLEAR && clear_done);
  always @(posedge clk) begin
    if (reset) begin
      state <= IDLE;
      selected <= 0;
    end else
      case (state)
        IDLE:
        if (request && objects_drained && producer_drained)
          state <= target[3] || selected == target[2:0] ? BIND : SELECT_BANK;
        SELECT_BANK:
        if (select_valid && select_ready) begin
          selected <= target[2:0];
          state <= BIND;
        end
        BIND: if (bind_valid && transfer_ready) state <= WAIT_ACK;
        WAIT_ACK: if (transfer_done) state <= target[3] ? WAIT_CLEAR : IDLE;
        WAIT_CLEAR: if (clear_done) state <= IDLE;
      endcase
  end
endmodule
