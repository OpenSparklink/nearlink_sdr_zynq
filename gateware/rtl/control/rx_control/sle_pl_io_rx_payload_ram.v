// SPDX-License-Identifier: AGPL-3.0-only
// A single 512 x 32 snapshot, with whole-word l_clk writes and a one-cycle
// synchronous AXI-clock read. The mailbox grants the CPU a frozen bank.
// Scrub reads retire the output register and never publish collision data.
module sle_pl_io_rx_payload_ram #(
    parameter integer SECURITY = 0,
    parameter integer RX_RETAIN_SLOTS = 0,
    parameter integer RETAINED_IO_ONLY = 0
) (
    input wire l_clk,
    input wire source_resetn,
    input wire source_idle,
    input wire source_destroy,
    input wire snapshot_release,
    output reg phy_ram_we_src,
    output reg [8:0] phy_ram_waddr_src,
    output reg snapshot_scrub,
    output reg snapshot_destroyed,
    input wire copy_start,
    input wire copy_byte,
    input wire copy_last,
    input wire erase_done,
    input wire phy_cancel_src,
    input wire phy_frame_valid_src,
    input wire [10:0] phy_copy_addr_src,
    input wire [7:0] phy_read_data_src,
    // CPU side, including the synchronized scrub indication
    input wire s_axi_aclk,
    input wire scrub_cpu,
    input wire rx_slot_read_cpu,
    input wire fast_read_cpu,
    input wire phy_ram_re_cpu,
    input wire [8:0] rx_slot_addr_cpu,
    input wire [11:0] s_axi_araddr,
    output reg [31:0] phy_ram_rdata_cpu
);
  (* ram_style="block" *) reg [31:0] phy_payload_ram[0:511];
  reg [8:0] snapshot_scrub_address;
  reg [31:0] phy_ram_wdata_src, phy_pack_src;
  reg [31:0] phy_pack_next_src;

  // Start each word at zero so a short final word cannot expose stale bytes.
  always @* begin
    phy_pack_next_src = (phy_copy_addr_src[1:0] == 0) ? 32'd0 : phy_pack_src;
    phy_pack_next_src[phy_copy_addr_src[1:0]*8+:8] = phy_read_data_src;
  end

  // Register the complete word on COPY. SEAL commits the last write
  // before POP releases the parser bank or the retained COPY reference.
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      phy_ram_we_src <= 0;
      phy_ram_waddr_src <= 0;
      phy_ram_wdata_src <= 0;
      phy_pack_src <= 0;
    end else begin
      phy_ram_we_src <= 0;
      if (erase_done) begin
        phy_pack_src <= 0;
        phy_ram_wdata_src <= 0;
      end else if (copy_start) begin
        phy_pack_src <= 0;
      end else if (copy_byte) begin
        phy_pack_src <= phy_pack_next_src;
        if (phy_copy_addr_src[1:0] == 3 || copy_last) begin
          phy_ram_we_src <= 1;
          phy_ram_waddr_src <= phy_copy_addr_src[10:2];
          phy_ram_wdata_src <= phy_pack_next_src;
        end
      end
    end
  end

  // The public snapshot is a second plaintext copy. Its source-domain
  // writer physically erases it on RELEASE and destruction; the matching
  // mailbox ACK/owner quiet wait for the entire scan.
  always @(posedge l_clk) begin
    if (!source_resetn) begin
      snapshot_scrub <= SECURITY != 0;
      snapshot_scrub_address <= 0;
      snapshot_destroyed <= 0;
    end else begin
      if (!source_destroy) snapshot_destroyed <= 0;
      if (snapshot_scrub) begin
        if (snapshot_scrub_address == 511) begin
          snapshot_scrub <= 0;
          snapshot_destroyed <= source_destroy;
        end else snapshot_scrub_address <= snapshot_scrub_address + 1'b1;
      end else if (snapshot_release || (SECURITY && source_destroy &&
                !snapshot_destroyed && source_idle)) begin
        snapshot_scrub <= 1;
        snapshot_scrub_address <= 0;
      end
    end
  end
  wire snapshot_write = phy_ram_we_src && (RX_RETAIN_SLOTS || !phy_cancel_src) && phy_frame_valid_src;
  wire [8:0] snapshot_waddr = snapshot_scrub ? snapshot_scrub_address : phy_ram_waddr_src;
  always @(posedge l_clk)
    if (source_resetn && (snapshot_scrub || snapshot_write))
      phy_payload_ram[snapshot_waddr] <= snapshot_scrub ? 32'd0 : phy_ram_wdata_src;

  // Read zeroed address 0 while the writer scrubs, also retiring the BRAM
  // output register without adding an array/read-register reset mux.
  wire phy_slot_read_cpu = RX_RETAIN_SLOTS && rx_slot_read_cpu;
  wire [11:0] payload_offset_cpu = s_axi_araddr - 12'h160;
  wire [8:0] phy_ram_raddr_cpu = scrub_cpu ? 9'd0 :
        ((RETAINED_IO_ONLY && !fast_read_cpu) || phy_slot_read_cpu) ? rx_slot_addr_cpu : payload_offset_cpu[10:2];
  always @(posedge s_axi_aclk)
    if (phy_slot_read_cpu || phy_ram_re_cpu || scrub_cpu)
      phy_ram_rdata_cpu <= phy_payload_ram[phy_ram_raddr_cpu];
endmodule
