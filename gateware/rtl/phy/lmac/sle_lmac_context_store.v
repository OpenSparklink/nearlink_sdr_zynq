// SPDX-License-Identifier: AGPL-3.0-only
// One synchronous read and one write per context switch. The owner checks
// its fence again on the pending cycle before accepting the loaded slot.
module sle_lmac_context_store #(
    parameter integer WIDTH = 64,
    parameter integer CONTEXT_COUNT = 8,
    parameter integer ID_WIDTH = 64,
    parameter integer CHECK_DUPLICATE_IN_HW = 1,
    parameter integer SNAPSHOT_INITIALIZED = 0
) (
    input wire clk,
    input wire reset,
    input wire clear_slot,
    input wire [2:0] erase_slot,
    input wire switch_start,
    input wire [2:0] context_switch_slot,
    input wire context_switch_accept,
    input wire [WIDTH-1:0] current_state,
    input wire install_accept,
    input wire [ID_WIDTH-1:0] install_context,
    output wire [2:0] context_slot,
    output wire switch_pending,
    output wire [WIDTH-1:0] saved_state,
    output wire restore_empty,
    output wire [2:0] restore_slot,
    output wire duplicate_context
);
  localparam SLOT_WIDTH = $clog2(CONTEXT_COUNT);
  localparam SW_IDLE = 1'b0, SW_LOAD = 1'b1;
  reg sw_state;
  reg [SLOT_WIDTH-1:0] selected, sw_target;
  reg [CONTEXT_COUNT-1:0] slot_initialized;
  (* ram_style = "block" *) reg [WIDTH-1:0] saved_ram[0:CONTEXT_COUNT-1];
  reg [WIDTH-1:0] saved_q;

  assign context_slot   = selected;
  assign switch_pending = sw_state == SW_LOAD;
  assign restore_slot   = sw_target;
  wire [2:0] write_slot = clear_slot ? erase_slot : selected;
  wire [SLOT_WIDTH-1:0] read_slot = context_switch_slot[SLOT_WIDTH-1:0];
  // Only the bitmap resets. Erase has priority on the write port.
  always @(posedge clk) begin
    if (clear_slot || switch_start)
      saved_ram[write_slot] <= clear_slot ? {WIDTH{1'b0}} : current_state;
    if (switch_start && (SNAPSHOT_INITIALIZED || !clear_slot)) saved_q <= saved_ram[read_slot];
  end

  if (SNAPSHOT_INITIALIZED) begin : snapshot
    // RX qualifies the raw read at the cursor and metadata registers.
    reg target_initialized;
    always @(posedge clk) begin
      if (switch_start) target_initialized <= slot_initialized[read_slot];
      else if (clear_slot && erase_slot == sw_target) target_initialized <= 0;
    end
    assign saved_state   = saved_q;
    assign restore_empty = !target_initialized;
  end else begin : live_bitmap
    // TX masks the entire word using the bitmap at restore time.
    assign restore_empty = !slot_initialized[sw_target];
    assign saved_state   = slot_initialized[sw_target] ? saved_q : {WIDTH{1'b0}};
  end

  always @(posedge clk) begin
    if (reset) begin
      sw_state <= SW_IDLE;
      selected <= 0;
      slot_initialized <= 0;
    end else if (clear_slot) slot_initialized[erase_slot] <= 0;
    else if (switch_start) begin
      sw_state <= SW_LOAD;
      sw_target <= read_slot;
      slot_initialized[selected] <= 1'b1;
    end else if (switch_pending) begin
      sw_state <= SW_IDLE;
      if (context_switch_accept) selected <= sw_target;
    end
  end
  if (CHECK_DUPLICATE_IN_HW) begin : directory
    reg [ID_WIDTH-1:0] connection[0:CONTEXT_COUNT-1];
    reg [CONTEXT_COUNT-1:0] occupied;
    always @(posedge clk) begin
      if (reset) occupied <= 0;
      else if (install_accept) begin
        occupied[selected]   <= 1'b1;
        connection[selected] <= install_context;
      end
    end
    wire [CONTEXT_COUNT-1:0] duplicate;
    genvar i;
    for (i = 0; i < CONTEXT_COUNT; i = i + 1) begin : identity
      assign duplicate[i] = occupied[i] && i != selected && connection[i] == install_context;
    end
    assign duplicate_context = |duplicate;
  end else assign duplicate_context = 1'b0;
endmodule
