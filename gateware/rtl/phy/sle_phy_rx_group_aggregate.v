// SPDX-License-Identifier: AGPL-3.0-only
// Register one group of header and body verdicts from the four FT1 lanes.
module sle_phy_rx_group_aggregate #(
    parameter GROUP_AGGREGATE = 0
) (
    input wire clk,
    input wire clear,
    input wire access16,
    input wire [3:0] ev_header_ok,
    input wire [3:0] ev_body_ok,
    input wire [3:0] ev_body_fail,
    input wire [3:0] ev_truncated,
    input wire [127:0] sync32,
    input wire [79:0] ev_info,
    input wire [23:0] terminal_low,
    output reg agg_hdr_valid,
    output reg [3:0] agg_hdr_lanes,
    output reg [3:0] agg_hdr_agree_lanes,
    output reg [3:0] agg_hdr_within24_lanes,
    output reg [31:0] agg_hdr_sync32,
    output reg [19:0] agg_hdr_info,
    output reg agg_body_valid,
    output reg [3:0] agg_body_ok_lanes,
    output reg [3:0] agg_body_fail_lanes,
    output reg [3:0] agg_body_trunc_lanes,
    output reg [31:0] agg_body_sync32,
    output reg [19:0] agg_body_info,
    // Four six-bit sync tags in discriminator samples at rate 3.
    output reg [23:0] agg_body_sync_low,
    output reg [23:0] agg_terminal_low
);
  genvar g;
  // Only truncation can originate on several real lanes at once. Keep the
  // header leader and its peer mask together even for coincident verdicts.
  function [1:0] first_lane(input [3:0] lanes_valid);
    first_lane = lanes_valid[0] ? 0 : lanes_valid[1] ? 1 : lanes_valid[2] ? 2 : 3;
  endfunction
  generate
    if (GROUP_AGGREGATE) begin : aggregate
      wire [31:0] samples[0:3];
      wire [19:0] infos[0:3];
      wire [3:0] bodies = ev_body_ok | ev_body_fail | ev_truncated;
      wire [1:0] head = first_lane(ev_header_ok);
      wire [1:0] body = first_lane(bodies);
      wire [31:0] head_tag = samples[head];
      wire [3:0] within_span, agree;
      wire [23:0] low_tags;
      for (g = 0; g < 4; g = g + 1) begin : peers
        assign samples[g] = sync32[g*32+:32];
        assign infos[g]   = ev_info[g*20+:20];
        // Subtract modulo 2^32 before narrowing. Both windows fit in a
        // signed byte, so share the sign-extension check across them.
        (* use_dsp = "yes" *) wire [31:0] distance;
        assign distance = samples[g] - head_tag;
        wire fits_byte = !(|distance[31:7]) || (&distance[31:7]);
        wire signed [7:0] delta = distance[7:0];
        wire signed [7:0] near_span = access16 ? 8'sd32 : 8'sd8;
        wire near_head = fits_byte && delta >= -near_span && delta <= near_span;
        // A previously sealed bank can be eight from the claim even if
        // this beat's leader differs from the claim by sixteen.
        wire signed [7:0] peer_span = access16 ? 8'sd96 : 8'sd24;
        assign within_span[g] = fits_byte && delta >= -peer_span && delta <= peer_span;
        assign agree[g] = ev_header_ok[g] && near_head && infos[g] == infos[head];
        assign low_tags[g*6+:6] = access16 ? samples[g][7:2] : samples[g][5:0];
      end
      always @(posedge clk) begin
        agg_hdr_lanes <= clear ? 0 : ev_header_ok;
        agg_hdr_valid <= !clear && |ev_header_ok;
        agg_body_valid <= !clear && |bodies;
        agg_hdr_within24_lanes <= within_span;
        agg_hdr_agree_lanes <= agree;
        agg_hdr_sync32 <= head_tag;
        agg_hdr_info <= infos[head];
        agg_body_ok_lanes <= clear ? 0 : ev_body_ok;
        agg_body_fail_lanes <= clear ? 0 : ev_body_fail;
        agg_body_trunc_lanes <= clear ? 0 : ev_truncated;
        agg_body_sync32 <= samples[body];
        agg_body_info <= infos[body];
        agg_body_sync_low <= low_tags;
        agg_terminal_low <= terminal_low;
      end
    end else begin : no_aggregate
      initial begin
        agg_hdr_valid = 0;
        agg_hdr_lanes = 0;
        agg_hdr_agree_lanes = 0;
        agg_hdr_within24_lanes = 0;
        agg_hdr_sync32 = 0;
        agg_hdr_info = 0;
        agg_body_valid = 0;
        agg_body_ok_lanes = 0;
        agg_body_fail_lanes = 0;
        agg_body_trunc_lanes = 0;
        agg_body_sync32 = 0;
        agg_body_info = 0;
        agg_body_sync_low = 0;
        agg_terminal_low = 0;
      end
    end
  endgenerate
endmodule
