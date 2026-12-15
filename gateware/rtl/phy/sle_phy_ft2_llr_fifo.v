// SPDX-License-Identifier: AGPL-3.0-only
// Receive storage. Flushing the LLR queue leaves an unread snapshot intact.
module sle_phy_ft2_llr_fifo (
    input wire clk,
    flush,
    frame_start,
    input wire [5:0] cfg_slot,
    input wire active,
    soft_valid,
    input wire signed [7:0] soft_bit,
    input wire uncoded_body,
    core_ready,
    block_start,
    input wire [3:0] log_n,
    output wire overflow,
    output reg fifo_q_valid,
    output reg signed [7:0] fifo_q,
    input wire published_bank,
    byte_ready,
    input wire [7:0] byte_index,
    decoded_byte,
    rd_addr,
    output reg [7:0] rd_data
);
  reg [6:0] white;
  reg [10:0] write_ptr, read_ptr, reads_left;
  wire full = (write_ptr[9:0] == read_ptr[9:0]) && (write_ptr[10] != read_ptr[10]);
  wire read_issue = active && (uncoded_body || (core_ready && reads_left != 0)) && write_ptr != read_ptr;
  wire write_issue = active && soft_valid;
  assign overflow = write_issue && full;
  reg signed [7:0] fifo[0:1023];
  always @(posedge clk) begin
    if (frame_start) white <= {1'b1, cfg_slot};
    else if (write_issue) white <= {white[5:0], 1'b0} ^ (white[6] ? 7'h11 : 7'h00);
    if (write_issue && !full) fifo[write_ptr[9:0]] <= white[6] ? -soft_bit : soft_bit;
    if (read_issue) fifo_q <= fifo[read_ptr[9:0]];
    if (flush) begin
      write_ptr <= 0;
      read_ptr <= 0;
      reads_left <= 0;
      fifo_q_valid <= 0;
    end else begin
      if (write_issue) write_ptr <= write_ptr + 1'b1;
      if (read_issue) read_ptr <= read_ptr + 1'b1;
      if (block_start) reads_left <= 11'd1 << log_n;
      else if (read_issue && !uncoded_body) reads_left <= reads_left - 1'b1;
      fifo_q_valid <= read_issue;
    end
  end

  // Read the published bank while assembling the next candidate in the other.
  reg [7:0] payload[0:511];
  always @(posedge clk) begin
    rd_data <= payload[{published_bank, rd_addr}];
    if (byte_ready) payload[{!published_bank, byte_index}] <= decoded_byte;
  end
endmodule
