// SPDX-License-Identifier: AGPL-3.0-only
// Single write port shared by frame copy, authenticated plaintext and scrub.
// Session teardown covers both payload banks and the owner's RX history.
module sle_phy_rx_payload_store #(
    parameter integer LONG_TX = 0,
    parameter RESIDENT_CACHE = 0,
    parameter integer SECURITY = 0
) (
    input wire clk,
    input wire queue_rst,
    input wire tail,
    input wire copy_write,
    input wire [10:0] copy_addr,
    input wire [7:0] s_rd_data,
    input wire plain_write,
    input wire [10:0] crypto_plain_index,
    input wire [7:0] crypto_plain_data,
    input wire read_enable,
    input wire read_slot,
    input wire [10:0] rd_addr,
    output reg [7:0] rd_data,

    input wire queue_idle,
    input wire slots_idle,
    input wire reclaim_erase,
    input wire reclaim_slot,
    input wire private_erase,
    input wire security_destroy,
    input wire erase_write,
    input wire [(LONG_TX ? 14 : 11):0] erase_address,
    output wire scrub_busy,
    output reg security_cleared,
    output wire history_write_zero,
    output wire [11:0] history_address
);
  (* ram_style = "block" *) reg [7:0] payload_ram[0:4095];
  reg scrub_active, scrub_all;
  reg [11:0] scrub_address, scrub_end;
  reg [1:0] scrub_pending;
  assign scrub_busy = scrub_active || |scrub_pending;

  // The external cursor keeps the TX bank stride. Its first 256 bytes per
  // bank own the history port, including during a full-session erase.
  localparam TX_BYTE_BITS = LONG_TX ? 11 : 8;
  wire history_erase = RESIDENT_CACHE && erase_write && erase_address[TX_BYTE_BITS-1:0] < 256;
  wire history_scrub = scrub_active && scrub_all && !history_erase;
  assign history_address = history_erase ?
      {erase_address[TX_BYTE_BITS+3:TX_BYTE_BITS], erase_address[7:0]} : scrub_address;
  assign history_write_zero = history_erase || history_scrub;

  // The RAM is scrubbed through its write port. The consume
  // edge reads the OLD head; consumers must qualify that byte by the edge's
  // frame_valid. Unsealed/stale bytes are never a publishable frame.
  wire payload_write = scrub_active || plain_write || copy_write;
  wire [11:0] payload_write_address = scrub_active ? scrub_address :
        {tail, plain_write ? crypto_plain_index : copy_addr};
  wire [7:0] payload_write_data = scrub_active ? 8'd0 : plain_write ? crypto_plain_data : s_rd_data;
  always @(posedge clk) begin
    if (payload_write) payload_ram[payload_write_address] <= payload_write_data;
  end

  always @(posedge clk) begin
    if (SECURITY && scrub_active && scrub_all) rd_data <= 0;
    else if (read_enable) rd_data <= payload_ram[{read_slot, rd_addr}];
  end

  // A secure build erases the actual published/private RAM after its last
  // read and release. Failed unpublished copies are erased too. Reset uses
  // the ordinary write port, preserving block RAM inference.
  always @(posedge clk) begin
    if (queue_rst) begin
      scrub_active <= SECURITY != 0;
      scrub_all <= 1;
      scrub_address <= 0;
      scrub_end <= 4095;
      scrub_pending <= 0;
      security_cleared <= 0;
    end else if (SECURITY) begin
      if (!security_destroy) security_cleared <= 0;
      // Only nonempty secure frames request reclamation scrubs. Failed
      // unpublished LMAC copies always belong to the window bank.
      if (reclaim_erase) scrub_pending[reclaim_slot] <= 1;
      if (private_erase) scrub_pending[0] <= 1;

      if (scrub_active) begin
        if (scrub_all && history_erase) begin
          // Completion certifies both RAMs, including a contested last byte.
          scrub_address <= scrub_address;
        end else if (scrub_address == scrub_end) begin
          scrub_active <= 0;
          if (scrub_all && security_destroy) security_cleared <= 1;
        end else scrub_address <= scrub_address + 1'b1;
      end else if (security_destroy && !security_cleared && queue_idle && slots_idle) begin
        scrub_active <= 1;
        scrub_all <= 1;
        scrub_address <= 0;
        scrub_end <= 4095;
        scrub_pending <= 0;
      end else if (|scrub_pending && queue_idle) begin
        // Scrub one complete 2 KiB bank. If both are pending, take bank 0
        // first and keep bank 1 pending until the next idle interval.
        scrub_active <= 1;
        scrub_all <= 0;
        scrub_address <= {!scrub_pending[0], 11'd0};
        scrub_end <= {!scrub_pending[0], 11'h7ff};
        scrub_pending[!scrub_pending[0]] <= 0;
      end
    end
  end
endmodule
