// SPDX-License-Identifier: AGPL-3.0-only
// Byte-addressed AXI3 slave. Response completion is independent of channel
// acceptance; the test can hold B or inject a response error.
module axi3_dma_memory #(
    parameter BASE = 32'h10000000
) (
    input wire clk,
    resetn,
    input wire hold_b,
    hold_cq_b,
    fail_read,
    fail_write,
    input wire [0:0] m_axi_dma_awid,
    input wire [31:0] m_axi_dma_awaddr,
    input wire [3:0] m_axi_dma_awlen,
    input wire [2:0] m_axi_dma_awsize,
    input wire [1:0] m_axi_dma_awburst,
    input wire [1:0] m_axi_dma_awlock,
    input wire [3:0] m_axi_dma_awcache,
    input wire [2:0] m_axi_dma_awprot,
    input wire [3:0] m_axi_dma_awqos,
    input wire m_axi_dma_awvalid,
    output reg m_axi_dma_awready,
    input wire [0:0] m_axi_dma_wid,
    input wire [63:0] m_axi_dma_wdata,
    input wire [7:0] m_axi_dma_wstrb,
    input wire m_axi_dma_wlast,
    input wire m_axi_dma_wvalid,
    output reg m_axi_dma_wready,
    output reg [0:0] m_axi_dma_bid,
    output reg [1:0] m_axi_dma_bresp,
    output reg m_axi_dma_bvalid,
    input wire m_axi_dma_bready,
    input wire [0:0] m_axi_dma_arid,
    input wire [31:0] m_axi_dma_araddr,
    input wire [3:0] m_axi_dma_arlen,
    input wire [2:0] m_axi_dma_arsize,
    input wire [1:0] m_axi_dma_arburst,
    input wire [1:0] m_axi_dma_arlock,
    input wire [3:0] m_axi_dma_arcache,
    input wire [2:0] m_axi_dma_arprot,
    input wire [3:0] m_axi_dma_arqos,
    input wire m_axi_dma_arvalid,
    output reg m_axi_dma_arready,
    output reg [0:0] m_axi_dma_rid,
    output reg [63:0] m_axi_dma_rdata,
    output reg [1:0] m_axi_dma_rresp,
    output reg m_axi_dma_rlast,
    output reg m_axi_dma_rvalid,
    input wire m_axi_dma_rready
);
  reg [31:0] mem[0:18431];
  reg [31:0] random_bits = 32'hf67ba229;
  integer ra, wa, rbeats, wbeats;
  integer rx_commits, cq_commits, read_bursts, write_bursts;
  reg ractive, wactive, b_pending, rx_write;
  reg ar_stalled, aw_stalled, w_stalled;
  reg [54:0] saved_ar, saved_aw;
  reg [73:0] saved_w;
  wire [54:0] ar_signals = {
    m_axi_dma_arid,
    m_axi_dma_araddr,
    m_axi_dma_arlen,
    m_axi_dma_arsize,
    m_axi_dma_arburst,
    m_axi_dma_arlock,
    m_axi_dma_arcache,
    m_axi_dma_arprot,
    m_axi_dma_arqos
  };
  wire [54:0] aw_signals = {
    m_axi_dma_awid,
    m_axi_dma_awaddr,
    m_axi_dma_awlen,
    m_axi_dma_awsize,
    m_axi_dma_awburst,
    m_axi_dma_awlock,
    m_axi_dma_awcache,
    m_axi_dma_awprot,
    m_axi_dma_awqos
  };
  wire [73:0] w_signals = {m_axi_dma_wid, m_axi_dma_wdata, m_axi_dma_wstrb, m_axi_dma_wlast};
  wire ar_fire = m_axi_dma_arvalid && m_axi_dma_arready;
  wire aw_fire = m_axi_dma_awvalid && m_axi_dma_awready;
  wire w_fire = m_axi_dma_wvalid && m_axi_dma_wready;

  task check_address(input [31:0] addr, input [3:0] len, input [2:0] size, input [1:0] burst);
    if (addr < BASE || addr + 8*(len+1) > BASE + 32'h12000 ||
        addr[2:0] != 0 || size != 3 || burst != 1 ||
        {1'b0, addr[11:0]} + 8*(len+1) > 4096)
      $fatal(1, "AXI3 address=%h len=%d size=%d burst=%d", addr, len, size, burst);
  endtask

  always @(posedge clk) begin
    if (!resetn) begin
      m_axi_dma_arready <= 0;
      m_axi_dma_awready <= 0;
      m_axi_dma_wready <= 0;
      m_axi_dma_rvalid <= 0;
      m_axi_dma_bvalid <= 0;
      m_axi_dma_rid <= 0;
      m_axi_dma_bid <= 0;
      ractive <= 0;
      wactive <= 0;
      b_pending <= 0;
      ar_stalled <= 0;
      aw_stalled <= 0;
      w_stalled <= 0;
      rx_commits <= 0;
      cq_commits <= 0;
      read_bursts <= 0;
      write_bursts <= 0;
    end else begin
      if (ar_stalled && (m_axi_dma_arvalid !== 1'b1 || ar_signals !== saved_ar))
        $fatal(1, "AXI3 AR changed before handshake");
      if (aw_stalled && (m_axi_dma_awvalid !== 1'b1 || aw_signals !== saved_aw))
        $fatal(1, "AXI3 AW changed before handshake");
      if (w_stalled && (m_axi_dma_wvalid !== 1'b1 || w_signals !== saved_w))
        $fatal(1, "AXI3 W changed before handshake");
      ar_stalled <= m_axi_dma_arvalid && !m_axi_dma_arready;
      aw_stalled <= m_axi_dma_awvalid && !m_axi_dma_awready;
      w_stalled <= m_axi_dma_wvalid && !m_axi_dma_wready;
      saved_ar <= ar_signals;
      saved_aw <= aw_signals;
      saved_w <= w_signals;
      random_bits <= {
        random_bits[30:0], random_bits[31] ^ random_bits[21] ^ random_bits[1] ^ random_bits[0]
      };
      m_axi_dma_arready <= !ractive && !ar_fire && random_bits[0];
      m_axi_dma_awready <= !wactive && !b_pending && !m_axi_dma_bvalid && !aw_fire && random_bits[1];
      m_axi_dma_wready <= wactive && !(w_fire && wbeats == 1) && random_bits[2];
      if (ar_fire) begin
        if (ractive || m_axi_dma_arid != 0 || m_axi_dma_arlock != 0 ||
            m_axi_dma_arcache != 3 || m_axi_dma_arprot != 0 || m_axi_dma_arqos != 0)
          $fatal(1, "AXI3 invalid AR");
        check_address(m_axi_dma_araddr, m_axi_dma_arlen, m_axi_dma_arsize, m_axi_dma_arburst);
        m_axi_dma_rid <= m_axi_dma_arid;
        ra <= (m_axi_dma_araddr - BASE) >> 2;
        rbeats <= int'(m_axi_dma_arlen) + 1;
        ractive <= 1;
        read_bursts <= read_bursts + 1;
      end
      if (m_axi_dma_rvalid && m_axi_dma_rready) begin
        if (!ractive || m_axi_dma_rlast !== (rbeats == 1)) $fatal(1, "AXI3 RLAST/length mismatch");
        m_axi_dma_rvalid <= 0;
        if (rbeats == 1) ractive <= 0;
        else begin
          ra <= ra + 2;
          rbeats <= rbeats - 1;
        end
      end else if (ractive && !m_axi_dma_rvalid && random_bits[3]) begin
        m_axi_dma_rvalid <= 1;
        m_axi_dma_rlast  <= rbeats == 1;
        m_axi_dma_rdata  <= {mem[ra+1], mem[ra]};
        m_axi_dma_rresp  <= fail_read ? 2 : 0;
      end
      if (aw_fire) begin
        if (wactive || b_pending || m_axi_dma_bvalid || m_axi_dma_awid != 0 ||
            m_axi_dma_awlock != 0 || m_axi_dma_awcache != 3 || m_axi_dma_awprot != 0 ||
            m_axi_dma_awqos != 0)
          $fatal(1, "AXI3 invalid AW");
        check_address(m_axi_dma_awaddr, m_axi_dma_awlen, m_axi_dma_awsize, m_axi_dma_awburst);
        m_axi_dma_bid <= m_axi_dma_awid;
        wa <= (m_axi_dma_awaddr - BASE) >> 2;
        wbeats <= int'(m_axi_dma_awlen) + 1;
        wactive <= 1;
        rx_write <= m_axi_dma_awaddr >= BASE + 32'ha000;
        write_bursts <= write_bursts + 1;
      end
      if (w_fire) begin
        if (!wactive || m_axi_dma_wid !== m_axi_dma_bid ||
            m_axi_dma_wlast !== (wbeats == 1) ||
            (m_axi_dma_wstrb !== 8'hff && (wbeats != 1 || m_axi_dma_wstrb !== 8'h0f)))
          $fatal(1, "AXI3 WID/WLAST/length/strobes mismatch");
        for (int i = 0; i < 8; i++)
        if (m_axi_dma_wstrb[i]) mem[wa+i/4][(i%4)*8+:8] <= m_axi_dma_wdata[i*8+:8];
        wa <= wa + 2;
        wbeats <= wbeats - 1;
        if (wbeats == 1) begin
          wactive   <= 0;
          b_pending <= 1;
        end
      end
      if (b_pending && !hold_b && (rx_write || !hold_cq_b) && random_bits[4]) begin
        m_axi_dma_bvalid <= 1;
        m_axi_dma_bresp <= fail_write ? 2 : 0;
        b_pending <= 0;
      end
      if (m_axi_dma_bvalid && m_axi_dma_bready) begin
        m_axi_dma_bvalid <= 0;
        if (rx_write) rx_commits <= rx_commits + 1;
        else cq_commits <= cq_commits + 1;
      end
    end
  end
endmodule
