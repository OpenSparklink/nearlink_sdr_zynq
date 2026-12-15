// SPDX-License-Identifier: AGPL-3.0-only
// AR selects one of nine banks. Capture only that bank, then merge the held
// words while the transport registers the AXI response on the next edge.
module sle_io_mmio_read #(
    parameter integer USE_BUILD_ID = 0,
    parameter integer RX_RESERVATIONS = 0,
    parameter integer DMA_MASTER = 0,
    parameter integer SECURITY_ENABLED = 0,
    parameter integer TX_LMAC = 0,
    parameter integer SEC_SUBSYSTEM = 0,
    parameter integer TIMED_PHY = 0,
    parameter integer TIMED_FASTLOCK = 0,
    parameter integer LONG_TX = 0,
    parameter integer FT2_LINK = 0,
    parameter integer PS_RETAINED_SCHEDULE = 0,
    parameter integer RESIDENT = 0,
    parameter integer SELF_MASK_TAIL_PAIRS = -1,
    parameter [13:0] SLIO_REG_IRQ_MASK = 14'h058,
    parameter [13:0] SLIO_REG_IRQ_CLEAR = 14'h07c
) (
    input wire s_axi_aclk,
    input wire read_start,
    input wire [13:0] s_axi_araddr,
    input wire [31:0] instant_read_data,
    input wire [31:0] fastlock_read_data,
    input wire [31:0] dma_mmio_rdata,
    input wire stop_busy,
    input wire stop_available,
    input wire irq_any,
    input wire quarantined,
    input wire busy_port,
    input wire bound,
    input wire [7:0] irq_mask,
    input wire [7:0] irq_raw,
    input wire [31:0] command_ack,
    input wire [3:0] code,
    input wire [31:0] time_token,
    input wire [31:0] time_ack,
    input wire [31:0] instant_active_phy,
    input wire [6:0] nonrx_count,
    input wire [6:0] rx_count,
    input wire [3:0] health,
    input wire [31:0] stop_ack,
    input wire clear_done,
    input wire [2:0] mode,
    input wire event_live,
    input wire event_released,
    input wire event_terminal,
    input wire [1:0] needs_retire,
    input wire [31:0] time_read_data,
    input wire bundle_retired,
    input wire [31:0] stop_summary,
    input wire [31:0] stop_sample,
    input wire [31:0] stop_identity,
    input wire [2:0] target,
    input wire [2:0] active_slot,
    input wire schedule_bound,
    input wire schedule_rejected,
    input wire schedule_pending,
    output reg [31:0] read_data_merged
);
  // The board build supplies a constant module. Standalone simulations use zero.
  wire [255:0] build_id;
  if (USE_BUILD_ID) begin : board_identity
    sle_io_build_id installed (.value(build_id));
  end else assign build_id = 0;
  localparam [31:0] SLIO_CAP_SEC_SUBSYSTEM = 32'h00040000;
  localparam [31:0] SLIO_CAP_IRQ = 32'h00100000;
  localparam [31:0] SLIO_CAP_DMA_OBJECTS = 32'h00000002;
  localparam [13:0] SLIO_REG_IRQ_PENDING = 14'h05c, SLIO_REG_IRQ = 14'h078;
  wire dma_mmio_read = s_axi_araddr >= 14'h600 && s_axi_araddr <= 14'h62c;
  wire [7:0] irq_pending = irq_raw & irq_mask;
  // Decode MMIO banks locally on AR, merge only the selected read data.
  wire read_aligned = s_axi_araddr[1:0] == 0;
  wire read_mmio = s_axi_araddr[13:10] == 0;
  wire read_build_id = s_axi_araddr[9:5] == 1;
  wire read_instant = TIMED_PHY && s_axi_araddr >= 14'h2c0 && s_axi_araddr <= 14'h308;
  wire read_fastlock = TIMED_FASTLOCK && s_axi_araddr[13:6] == 8'h0d;
  wire [8:0] read_select = DMA_MASTER && dma_mmio_read ? 9'h100 :
      !read_mmio ? 9'd0 : read_build_id ? 9'h01 :
      !read_aligned ? 9'd0 : read_instant ? 9'h40 : read_fastlock ? 9'h80 :
      (9'b1 << s_axi_araddr[9:7]) & 9'h3f;
  reg [8:0] read_bank;
  reg [31:0] read_data_bank[0:8], read_hold[0:8];
  always @(posedge s_axi_aclk) if (read_start) read_bank <= read_select;

  // HP1 is another one-hot bank. Avoid a final 32-bit priority mux.
  always @* begin
    read_data_bank[6] = instant_read_data;
    read_data_bank[7] = fastlock_read_data;
    read_data_bank[8] = dma_mmio_rdata;
  end
  for (genvar rd = 0; rd < 9; rd = rd + 1) begin : capture_read_bank
    always @(posedge s_axi_aclk)
      if (read_start && read_select[rd])
        read_hold[rd] <= read_data_bank[rd];
  end
  integer read_index;
  always @* begin
    read_data_merged = 0;
    for (read_index = 0; read_index < 9; read_index = read_index + 1)
    read_data_merged = read_data_merged | ({32{read_bank[read_index]}} & read_hold[read_index]);
  end

  always @* begin
    if (read_build_id) read_data_bank[0] = build_id[s_axi_araddr[4:2]*32+:32];
    else
      case (s_axi_araddr[6:2])
        5'h00: read_data_bank[0] = 32'h31494c53;
        5'h01: read_data_bank[0] = RX_RESERVATIONS ? 32'h00010001 : 32'h00010000;
        5'h02: read_data_bank[0] = 16384;
        5'h03:
        read_data_bank[0] = {
          27'd0, (stop_busy || stop_available), irq_any, quarantined, busy_port, bound
        };
        5'h10:
        read_data_bank[0] = 32'h1 | (DMA_MASTER ? SLIO_CAP_DMA_OBJECTS : 0) | (SECURITY_ENABLED ? 32'h80 : 0) | (TX_LMAC ? 32'h20000 : 0) |
          (SEC_SUBSYSTEM ? SLIO_CAP_SEC_SUBSYSTEM : 0) | SLIO_CAP_IRQ |
          (TIMED_PHY ? 32'h00080000 : 0) | (TIMED_FASTLOCK ? 32'h00000100 : 0) |
          (LONG_TX && TIMED_FASTLOCK && SECURITY_ENABLED && TX_LMAC && FT2_LINK ? 32'h00200000 : 0) |
          (LONG_TX && SECURITY_ENABLED && TX_LMAC && FT2_LINK ? 32'h00010000 : 0);
        SLIO_REG_IRQ_MASK[6:2]: read_data_bank[0] = {24'd0, irq_mask};
        SLIO_REG_IRQ_PENDING[6:2]: read_data_bank[0] = {24'd0, irq_pending};
        5'h1b: read_data_bank[0] = command_ack;
        5'h1c: read_data_bank[0] = code;
        SLIO_REG_IRQ[6:2], SLIO_REG_IRQ_CLEAR[6:2]: read_data_bank[0] = {24'd0, irq_raw};
        default: read_data_bank[0] = 0;
      endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h00:   read_data_bank[1] = time_token;
      5'h01:   read_data_bank[1] = time_ack;
      5'h06:   read_data_bank[1] = 1;
      5'h07:   read_data_bank[1] = bound ? instant_active_phy : 0;
      5'h08:   read_data_bank[1] = nonrx_count;
      5'h09:   read_data_bank[1] = rx_count;
      5'h0b:   read_data_bank[1] = health;
      5'h0d:   read_data_bank[1] = stop_ack;
      5'h16:   read_data_bank[1] = bound;
      5'h18:   read_data_bank[1] = quarantined;
      5'h19:   read_data_bank[1] = clear_done;
      5'h1a:   read_data_bank[1] = 2;
      5'h1b:   read_data_bank[1] = 2208;
      default: read_data_bank[1] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h0a: read_data_bank[2] = mode;
      5'h0b:
      read_data_bank[2] = {
        28'd0, event_live || needs_retire != 0, event_released, event_terminal, event_live
      };
      default: read_data_bank[2] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      0, 1, 2, 3, 4, 5, 6, 7, 8, 9: read_data_bank[3] = time_read_data;
      5'h0e: read_data_bank[3] = 'h800;
      5'h0f: read_data_bank[3] = bundle_retired;
      default: read_data_bank[3] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h05:   read_data_bank[4] = stop_ack;
      5'h06:   read_data_bank[4] = stop_summary;
      5'h07:   read_data_bank[4] = stop_sample;
      5'h08:   read_data_bank[4] = stop_identity;
      default: read_data_bank[4] = 0;
    endcase
  end
  always @* begin
    case (s_axi_araddr[6:2])
      5'h09:
      read_data_bank[5] = {
        PS_RETAINED_SCHEDULE != 0,
        RESIDENT != 0,
        15'd0,
        target,
        3'd0,
        schedule_bound,
        1'b0,
        active_slot,
        2'd0,
        schedule_rejected,
        schedule_pending
      };
      5'h0b: read_data_bank[5] = SELF_MASK_TAIL_PAIRS;
      default: read_data_bank[5] = 0;
    endcase
  end
endmodule
