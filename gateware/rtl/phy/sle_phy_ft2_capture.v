// SPDX-License-Identifier: AGPL-3.0-only
// Fixed 8-SPS acquisition. Samples in history are centered, band-limited ADC
// samples. Their physical labels include the FIR group-delay correction.
module sle_phy_ft2_capture (
    input wire clk,
    clear,
    search_enable,
    require_preamble,
    replay_enable,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [9:0] in_idx,
    input wire [30:0] ref_r,
    ref_i,
    input wire [63:0] sync_word,
    output reg start,
    output reg [9:0] sync_tag,
    output wire signed [11:0] carrier_step,
    output wire [11:0] carrier_end_phase,
    output wire [3:0] carrier_shift,
    output wire noisy_sync,
    output reg replay_valid,
    output wire signed [15:0] replay_i,
    replay_q,
    output reg [9:0] replay_idx
);
  wire f_valid;
  wire signed [15:0] fi, fq;
  wire [9:0] ftag;
  sle_phy_ft2_channel_filter filter (
      .clk(clk),
      .clear(clear),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .in_idx(in_idx),
      .valid(f_valid),
      .i(fi),
      .q(fq),
      .tag(ftag)
  );

  reg [8:0] write_addr;
  wire valid_score, pre_score;
  wire [5:0] score;
  wire [8:0] addr_score;
  wire [9:0] tag_score;
  sle_phy_ft2_capture_score scoring (
      .clk(clk),
      .clear(clear),
      .f_valid(f_valid),
      .fi(fi),
      .fq(fq),
      .ftag(ftag),
      .write_addr(write_addr),
      .ref_r(ref_r),
      .ref_i(ref_i),
      .valid_score(valid_score),
      .pre_score(pre_score),
      .score(score),
      .addr_score(addr_score),
      .tag_score(tag_score)
  );

  // Only the first phase needs permission to open a window. Keep accepting
  // its remaining scores even if search_enable drops before the midpoint.
  wire confirm_ready, center_valid, publish;
  wire [8:0] center_addr;
  wire [9:0] center_tag;
  sle_phy_ft2_candidate_rank ranking (
      .clk(clk),
      .clear(clear),
      .search_enable(search_enable && confirm_ready),
      .require_preamble(require_preamble),
      .valid_score(valid_score),
      .pre_score(pre_score),
      .score(score),
      .addr_score(addr_score),
      .tag_score(tag_score),
      .center_valid(center_valid),
      .center_addr(center_addr),
      .center_tag(center_tag)
  );

  wire [ 8:0] read_addr;
  wire [31:0] read_iq;
  sle_phy_ft2_confirm_core confirm (
      .clk(clk),
      .clear(clear),
      .center_valid(center_valid),
      .center_addr(center_addr),
      .sync_word(sync_word),
      .read_addr(read_addr),
      .read_iq(read_iq),
      .ready(confirm_ready),
      .publish(publish),
      .carrier_step(carrier_step),
      .carrier_end_phase(carrier_end_phase),
      .carrier_shift(carrier_shift),
      .noisy_sync(noisy_sync)
  );

  reg [8:0] peak_addr;
  reg [9:0] peak_tag;
  always @(posedge clk) begin
    if (!clear && center_valid) begin
      peak_addr <= center_addr;
      peak_tag  <= center_tag;
    end
  end

  // At continuous input the oldest confirmation read is 248 sync
  // samples plus the eight-phase ranking window and the score pipeline
  // behind the writer. The subsequent stride-eight reads catch up. Body
  // replay starts less than 192 input samples behind the live writer.
  // Separate simple dual-port banks allow a candidate and the current
  // packet body to read on the same clock even when the ADC never stalls.
  (* keep_hierarchy="yes" *)
  sle_phy_ft2_iq_history #(
      .OUTPUT_REG(1)
  ) confirmation_history (
      .clk(clk),
      .wr(f_valid),
      .wr_addr(write_addr),
      .wr_data({fi, fq}),
      .rd(1'b1),
      .rd_addr(read_addr),
      .rd_data(read_iq)
  );
  always @(posedge clk) begin
    if (clear) write_addr <= 0;
    else if (f_valid) write_addr <= write_addr + 1'b1;
  end
  reg replaying;
  reg [8:0] body_addr;
  reg [9:0] next_tag;
  wire read_body = replay_enable && replaying && body_addr != write_addr;
  (* keep_hierarchy="yes" *) sle_phy_ft2_iq_history replay_history (
      .clk(clk),
      .wr(f_valid),
      .wr_addr(write_addr),
      .wr_data({fi, fq}),
      .rd(read_body),
      .rd_addr(body_addr),
      .rd_data({replay_i, replay_q})
  );
  always @(posedge clk) begin
    start <= 0;
    replay_valid <= read_body;
    if (read_body) begin
      replay_idx <= next_tag;
      body_addr  <= body_addr + 1'b1;
      next_tag   <= next_tag + 1'b1;
    end
    if (clear) begin
      replaying <= 0;
      replay_valid <= 0;
    end else if (publish) begin
      start <= 1;
      sync_tag <= peak_tag - 248;
      replaying <= 1;
      replay_valid <= 0;
      body_addr <= peak_addr - 7;
      next_tag <= peak_tag - 7;
    end
  end
endmodule
