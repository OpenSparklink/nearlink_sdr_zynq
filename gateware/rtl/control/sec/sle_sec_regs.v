// SPDX-License-Identifier: AGPL-3.0-only
// AXI-Lite configuration, write-only staging window and public result reads.
module sle_sec_regs #(
    parameter PAIRED_WRITE  = 0,
    parameter START_HANDOFF = 0
) (
    input wire clk,
    input wire resetn,
    input wire [15:0] s_axi_awaddr,
    input wire s_axi_awvalid,
    output wire s_axi_awready,
    input wire [31:0] s_axi_wdata,
    input wire [3:0] s_axi_wstrb,
    input wire s_axi_wvalid,
    output wire s_axi_wready,
    output reg [1:0] s_axi_bresp,
    output reg s_axi_bvalid,
    input wire s_axi_bready,
    input wire [15:0] s_axi_araddr,
    input wire s_axi_arvalid,
    output wire s_axi_arready,
    output reg [31:0] s_axi_rdata,
    output reg [1:0] s_axi_rresp,
    output reg s_axi_rvalid,
    input wire s_axi_rready,

    input wire busy,
    input wire new_stop,
    input wire binding_fence,
    input wire wiping,
    input wire quiet,
    input wire done,
    input wire has_result_handle,
    input wire [7:0] status_code,
    input wire [7:0] result_length,
    input wire [31:0] ack,
    input wire [63:0] vault_handle,
    input wire [127:0] public_result_le,
    input wire [31:0] vault_public_data,
    output wire public_read,
    output wire [3:0] out_word,
    output reg [2:0] cfg_slot,
    output reg [63:0] cfg_handle,
    output reg [31:0] cfg_op,
    output reg [31:0] cfg_tag,
    output reg [31:0] cfg_length,
    output wire take_cmd,
    output wire stage_write,
    output wire [5:0] write_address,
    output wire [31:0] w_data
);
  localparam [15:0] SEC_ABI = 'h0400, SEC_CAPS = 'h0404, SEC_CMD = 'h0408,
      SEC_STATUS = 'h040c, SEC_SLOT = 'h0410, SEC_HANDLE_LO = 'h0414,
      SEC_HANDLE_HI = 'h0418, SEC_OP = 'h041c, SEC_TAG = 'h0420, SEC_ACK = 'h0424,
      SEC_RESULT_HANDLE_LO = 'h0428, SEC_RESULT_HANDLE_HI = 'h042c, SEC_LENGTH = 'h0430,
      SEC_RESULT_LENGTH = 'h0434, SEC_PUBLIC_IN = 'h0440, SEC_PUBLIC_OUT = 'h04c0,
      SEC_DHKEY_IN = 'h0500, SEC_CONFIRM_NONCE_IN = 'h0520, SEC_INPUT_END = 'h0540;

  // AXI-Lite write address and data may arrive independently. Scrub fences
  // invalidate an incomplete write, including any held secret W data.
  reg aw_held, w_held, aw_blocked, w_blocked;
  reg  [15:0] held_addr;
  wire [15:0] aw_addr = PAIRED_WRITE ? s_axi_awaddr : held_addr;
  reg  [31:0] held_data;
  assign w_data = PAIRED_WRITE ? s_axi_wdata : held_data;
  reg [3:0] held_strb;
  wire [3:0] w_strb = PAIRED_WRITE ? s_axi_wstrb : held_strb;
  wire write_pending = (PAIRED_WRITE ? s_axi_awvalid && s_axi_wvalid : aw_held && w_held) && !s_axi_bvalid;
  wire public_window = aw_addr >= SEC_PUBLIC_IN && aw_addr < SEC_PUBLIC_OUT;

  wire stage_window = public_window || (aw_addr >= SEC_CONFIRM_NONCE_IN && aw_addr < SEC_INPUT_END);
  wire write_config = aw_addr == SEC_SLOT || aw_addr == SEC_HANDLE_LO ||
      aw_addr == SEC_HANDLE_HI || aw_addr == SEC_OP || aw_addr == SEC_TAG ||
      aw_addr == SEC_LENGTH || aw_addr == SEC_CMD;
  // Busy rejects configuration writes through FINISH, so cfg_tag stays stable
  // from command acceptance through ACK, including a revoke or STOP.
  wire fenced = new_stop || binding_fence;
  wire blocked = busy || fenced;
  wire wr_err = blocked || (!PAIRED_WRITE && (aw_blocked || w_blocked)) ||
      aw_addr[1:0] != 0 || w_strb != 4'hf || !(stage_window || write_config);
  wire write_ok = write_pending && !wr_err;
  assign stage_write = write_ok && stage_window;
  assign take_cmd = write_ok && aw_addr == SEC_CMD;
  // Nonce and expected value windows map to words 40..43 and 44..47.
  assign write_address = public_window ? aw_addr[7:2] - 6'd16 : {1'b1, aw_addr[6:2]};

  always @(posedge clk) begin
    if (!resetn) begin
      {cfg_slot, cfg_handle, cfg_op, cfg_tag, cfg_length} <= 0;
    end else if (write_ok) begin
      case (aw_addr)
        SEC_SLOT: cfg_slot <= w_data[2:0];
        SEC_HANDLE_LO: cfg_handle[31:0] <= w_data;
        SEC_HANDLE_HI: cfg_handle[63:32] <= w_data;
        SEC_OP: cfg_op <= w_data;
        SEC_TAG: cfg_tag <= w_data;
        SEC_LENGTH: cfg_length <= w_data;
        default: ;
      endcase
    end
  end

  reg rd_err;
  reg [31:0] rd_data;
  assign out_word = s_axi_araddr[5:2];
  reg public_read_pending;
  wire read_xy = !busy && done && !fenced && result_length == 64 &&
      s_axi_araddr >= SEC_PUBLIC_OUT && s_axi_araddr < SEC_DHKEY_IN && s_axi_araddr[1:0] == 0;
  assign public_read = read_xy && s_axi_arvalid && s_axi_arready;
  always @* begin
    rd_data = 0;
    rd_err  = 0;
    case (s_axi_araddr)
      SEC_ABI: rd_data = 32'h00010000;
      SEC_CAPS: rd_data = START_HANDOFF ? 32'h00000035 : 32'h00000005;
      SEC_STATUS: rd_data = {16'b0, status_code, 4'b0, wiping, quiet, done, busy};
      SEC_SLOT: rd_data = {29'b0, cfg_slot};
      SEC_HANDLE_LO: rd_data = cfg_handle[31:0];
      SEC_HANDLE_HI: rd_data = cfg_handle[63:32];
      SEC_OP: rd_data = cfg_op;
      SEC_TAG: rd_data = cfg_tag;
      SEC_ACK: rd_data = ack;
      SEC_RESULT_HANDLE_LO: if (done && has_result_handle) rd_data = vault_handle[31:0];
      SEC_RESULT_HANDLE_HI: if (done && has_result_handle) rd_data = vault_handle[63:32];
      SEC_LENGTH: rd_data = cfg_length;
      SEC_RESULT_LENGTH: if (done) rd_data = {24'b0, result_length};
      SEC_CMD: ;
      default:
      if (s_axi_araddr[1:0] != 0) rd_err = 1;
      else if (s_axi_araddr >= SEC_PUBLIC_OUT && s_axi_araddr < SEC_DHKEY_IN) begin
        if (done && !new_stop && {2'b0, out_word, 2'b0} < result_length)
          rd_data = result_length == 64 ? 32'b0 : public_result_le[{out_word[1:0], 5'b0}+:32];
      end else if ((s_axi_araddr >= SEC_PUBLIC_IN && s_axi_araddr < SEC_PUBLIC_OUT) ||
                   (s_axi_araddr >= SEC_CONFIRM_NONCE_IN && s_axi_araddr < SEC_INPUT_END)) begin
        rd_data = 0;
      end else rd_err = 1;
    endcase
  end

  assign s_axi_awready = resetn && (PAIRED_WRITE ? s_axi_wvalid : !aw_held) && !s_axi_bvalid;
  assign s_axi_wready  = resetn && (PAIRED_WRITE ? s_axi_awvalid : !w_held) && !s_axi_bvalid;
  assign s_axi_arready = resetn && !s_axi_rvalid && !public_read_pending;
  always @(posedge clk) begin
    if (!resetn) begin
      {aw_held, w_held, aw_blocked, w_blocked} <= 0;
      {held_addr, held_data, held_strb} <= 0;
      {s_axi_bvalid, s_axi_bresp} <= 0;
      {s_axi_rvalid, s_axi_rresp, s_axi_rdata} <= 0;
      public_read_pending <= 0;
    end else begin
      if (s_axi_bready) s_axi_bvalid <= 0;
      if (s_axi_rready) s_axi_rvalid <= 0;
      if (s_axi_awready && s_axi_awvalid) begin
        held_addr <= s_axi_awaddr;
        aw_held <= 1;
        aw_blocked <= blocked;
      end
      if (s_axi_wready && s_axi_wvalid) begin
        w_held <= 1;
        w_blocked <= blocked;
        held_data <= blocked ? 32'b0 : s_axi_wdata;
        held_strb <= s_axi_wstrb;
      end
      if (fenced) begin
        {aw_blocked, w_blocked} <= 2'b11;
        held_data <= 0;
      end
      if (write_pending) begin
        {aw_held, w_held} <= 0;
        held_data <= 0;
        s_axi_bvalid <= 1;
        s_axi_bresp <= wr_err ? 2'b10 : 2'b00;
      end
      if (public_read_pending) begin
        // Recheck the fence after AR, before exposing the registered XY word.
        s_axi_rdata <= !fenced ? vault_public_data : 32'b0;
        s_axi_rvalid <= 1;
        public_read_pending <= 0;
      end
      if (s_axi_arready && s_axi_arvalid) begin
        public_read_pending <= read_xy;
        s_axi_rvalid <= !read_xy;
        s_axi_rdata <= rd_data;
        s_axi_rresp <= rd_err ? 2'b10 : 2'b00;
      end
    end
  end
endmodule
