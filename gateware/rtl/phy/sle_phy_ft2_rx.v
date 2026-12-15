// SPDX-License-Identifier: AGPL-3.0-only
// The passive-only instantiation remains wired in the transport.
module sle_phy_ft2_rx (
    input wire clk,
    rst,
    enable,
    cancel,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [63:0] s_sample,
    input wire frame_pop,
    input wire [7:0] rd_addr,
    output wire [7:0] rd_data,
    output wire frame_valid,
    output wire [35:0] frame_header,
    output wire [63:0] frame_sync_sample,
    frame_last_sample,
    output wire [31:0] header_errors,
    data_errors,
    dropped_frames
);
  assign rd_data = 0;
  assign frame_valid = 0;
  assign frame_header = 0;
  assign frame_sync_sample = 0;
  assign frame_last_sample = 0;
  assign header_errors = 0;
  assign data_errors = 0;
  assign dropped_frames = 0;
endmodule
