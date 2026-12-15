// SPDX-License-Identifier: AGPL-3.0-only
// Count control and payload symbols, omitting pilots from the Q then I stream.
module sle_phy_ft2_llr_pack #(
    parameter integer DATA_BITS = 11,
    parameter integer PILOT_INTERVAL = 16
) (
    input wire clk,
    clear,
    take_sync,
    active,
    input wire [DATA_BITS-1:0] last_data_pos,
    input wire pilot4,
    no_data_pilot,
    input wire decision_valid,
    input wire signed [7:0] soft_i,
    soft_q,
    output reg payload,
    output wire pilot,
    end_symbol,
    payload_done,
    output reg llr_valid,
    llr_payload,
    llr_first,
    llr_last,
    output reg signed [7:0] llr
);
  reg [5:0] control_pos;
  reg [DATA_BITS-1:0] data_pos;
  reg [$clog2(PILOT_INTERVAL+1)-1:0] since_pilot;
  wire control_pilot = control_pos == 16 || control_pos == 33;
  wire data_pilot = !no_data_pilot && (pilot4 ? since_pilot == 4 : since_pilot == PILOT_INTERVAL);
  assign pilot = payload ? data_pilot : control_pilot;
  assign end_symbol = payload ? data_pos == last_data_pos : control_pos == 32;
  reg pending, pending_last;
  assign payload_done = pending && pending_last && llr_payload;

  always @(posedge clk) begin
    llr_valid <= 0;
    llr_first <= 0;
    llr_last  <= 0;
    if (clear) begin
      pending <= 0;
      llr_payload <= 0;
      llr <= 0;
    end else begin
      // A new sync suppresses even a pending I beat from the old candidate.
      if (pending) begin
        llr <= soft_i;
        llr_valid <= 1;
        llr_last <= pending_last;
        pending <= 0;
      end
      if (take_sync) begin
        pending <= 0;
        llr_valid <= 0;
        llr_last <= 0;
        payload <= 0;
        control_pos <= 0;
        data_pos <= 0;
        since_pilot <= 0;
      end else if (active && decision_valid) begin
        if (!pilot) begin
          llr <= soft_q;
          llr_valid <= 1;
          llr_payload <= payload;
          llr_first <= payload ? data_pos == 0 : control_pos == 0;
          pending <= 1;
          pending_last <= end_symbol;
        end
        if (payload) begin
          if (pilot) since_pilot <= 0;
          else begin
            since_pilot <= since_pilot + 1'b1;
            data_pos <= data_pos + 1'b1;
          end
        end else if (control_pos == (no_data_pilot ? 32 : 33)) payload <= 1;
        else control_pos <= control_pos + 1'b1;
      end
    end
  end
endmodule
