// SPDX-License-Identifier: AGPL-3.0-only
// TIME crosses an immutable request/ACK toggle. The source holds the full
// sample until a later request. HP1 streams the same ten words as pre-bind MMIO.
module sle_io_time_window (
    input wire s_axi_aclk,
    input wire s_axi_aresetn,
    input wire l_clk,
    input wire source_resetn,
    input wire snap_request,
    input wire waiting,
    input wire copying,
    input wire mmio_copy,
    input wire [63:0] now_src,
    input wire [63:0] base_src,
    input wire [63:0] epoch_src,
    input wire [31:0] now32_src,
    input wire [15:0] rx_capacity_drops_src,
    input wire epoch_valid_src,
    input wire sample_valid_src,
    input wire [3:0] word_index,
    input wire [3:0] read_index,
    input wire [3:0] health,
    input wire clock_fault_cpu,
    output wire capture_time,
    (* keep = "true" *) output reg [63:0] snap_now_cpu,
    (* keep = "true" *) output reg [63:0] snap_epoch_cpu,
    (* keep = "true" *) output reg [63:0] snap_base_cpu,
    (* keep = "true" *) output reg [31:0] snap_relative_cpu,
    (* keep = "true" *) output reg [3:0] snap_flags_cpu,
    output reg [31:0] time_word,
    output wire [31:0] time_read_data
);
  reg snap_ack;
  (* ASYNC_REG="TRUE" *) reg [1:0] snap_req_sync, snap_ack_sync;
  reg [63:0] snap_now, snap_epoch, snap_base;
  reg [31:0] snap_relative;
  reg [15:0] snap_drops;
  reg [ 3:0] snap_flags;
  (* keep = "true" *)reg [15:0] snap_drops_cpu;
  always @(posedge s_axi_aclk or negedge s_axi_aresetn)
    if (!s_axi_aresetn) snap_ack_sync <= 0;
    else snap_ack_sync <= {snap_ack_sync[0], snap_ack};

  (* max_fanout = 64 *) wire capture_time_cpu = waiting && snap_ack_sync[1] == snap_request;
  assign capture_time = capture_time_cpu;
  always @(posedge s_axi_aclk) begin
    // The observer exports the absolute pair counter and its low 32 bits.
    // STOP's clock-fault fallback uses zero until the first TIME capture.
    if (!s_axi_aresetn) snap_now_cpu[31:0] <= 0;
    else if (capture_time_cpu) snap_now_cpu[31:0] <= snap_now[31:0];
    if (capture_time_cpu) begin
      snap_now_cpu[63:32] <= snap_now[63:32];
      snap_epoch_cpu <= snap_epoch;
      snap_base_cpu <= snap_base;
      snap_relative_cpu <= snap_relative;
      snap_drops_cpu <= snap_drops;
      snap_flags_cpu <= snap_flags;
    end
  end
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      snap_req_sync <= 0;
      snap_ack <= 0;
    end else begin
      snap_req_sync <= {snap_req_sync[0], snap_request};
      if (snap_req_sync[1] != snap_ack) snap_ack <= snap_req_sync[1];
    end
  (* max_fanout = 64 *) wire capture_time_src = snap_req_sync[1] != snap_ack;
  always @(posedge l_clk)
    if (capture_time_src) begin
      snap_now <= now_src;
      snap_base <= base_src;
      snap_epoch <= epoch_src;
      snap_relative <= now32_src;
      snap_drops <= rx_capacity_drops_src;
      snap_flags <= {(&now_src), epoch_valid_src, 1'b0, sample_valid_src};
    end

  always @* begin
    time_word = 0;
    if (copying)
      case (word_index)
        0: time_word = 32'h32544c53;
        1: time_word = snap_now_cpu[31:0];
        2: time_word = snap_now_cpu[63:32];
        3: time_word = snap_base_cpu[31:0];
        4: time_word = snap_base_cpu[63:32];
        5: time_word = snap_epoch_cpu[31:0];
        6: time_word = snap_epoch_cpu[63:32];
        7: time_word = {28'd0, snap_flags_cpu & (clock_fault_cpu ? 4'b1000 : 4'b1111)};
        8: time_word = {16'd0, snap_drops_cpu};
        default: time_word = {28'd0, health};
      endcase
  end

  // A pre-bind snapshot has its own ten-word, read-only control bank.
  // The response BRAM and staging BRAM have no PS address or data inputs.
  (* ram_style="distributed" *) reg [31:0] time_words[0:9];
  always @(posedge s_axi_aclk) if (copying && mmio_copy) time_words[word_index] <= time_word;
  assign time_read_data = time_words[read_index];
endmodule
