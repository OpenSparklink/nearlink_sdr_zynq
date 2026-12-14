// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
// Simulation-only PLL clock source; this is not a PLL or clock-route proof.
module PLLE2_ADV #(
    parameter BANDWIDTH = "",
    COMPENSATION = "",
    DIVCLK_DIVIDE = 1,
    CLKFBOUT_MULT = 30,
    CLKOUT0_DIVIDE = 6,
    CLKOUT1_DIVIDE = 30,
    CLKIN1_PERIOD = 25.0
) (
    input PWRDWN,
    RST,
    CLKIN1,
    output reg CLKOUT0 = 0,
    CLKOUT1 = 0,
    output reg LOCKED = 0
);
    reg run0 = 1;
    always #2.5
        if (run0) CLKOUT0 = ~CLKOUT0;
        else CLKOUT0 = 0;
    always #12.5 CLKOUT1 = ~CLKOUT1;
    initial begin
        #30;
        LOCKED = 1;
    end
endmodule
module top_tb;
    reg ac = 0, c40 = 0, resetn = 0;
    always #5 ac = ~ac;
    always #12.5 c40 = ~c40;
    reg [4:0] awaddr = 0, araddr = 0;
    reg [31:0] wd = 0;
    reg [3:0] strobe = 15;
    reg awv = 0, wv = 0, br = 1, arv = 0, rr = 1;
    wire awr, wr, bv, arr, rv;
    wire [1:0] bp, rp;
    wire [31:0] rd;
    wire sclk, mosi, syncn;
    axi_vcxo_ctrl dut (
        .CLK_40MHz_FPGA(c40),
        .PPS_IN(1'b0),
        .CLKIN_10MHz(1'b0),
        .PPS_GPS(1'b0),
        .CLK_40M_DAC_nSYNC(syncn),
        .CLK_40M_DAC_SCLK(sclk),
        .CLK_40M_DAC_DIN(mosi),
        .s00_axi_aclk(ac),
        .s00_axi_aresetn(resetn),
        .s00_axi_awaddr(awaddr),
        .s00_axi_awprot(3'b0),
        .s00_axi_awvalid(awv),
        .s00_axi_awready(awr),
        .s00_axi_wdata(wd),
        .s00_axi_wstrb(strobe),
        .s00_axi_wvalid(wv),
        .s00_axi_wready(wr),
        .s00_axi_bresp(bp),
        .s00_axi_bvalid(bv),
        .s00_axi_bready(br),
        .s00_axi_araddr(araddr),
        .s00_axi_arprot(3'b0),
        .s00_axi_arvalid(arv),
        .s00_axi_arready(arr),
        .s00_axi_rdata(rd),
        .s00_axi_rresp(rp),
        .s00_axi_rvalid(rv),
        .s00_axi_rready(rr)
    );
    integer checks = 0, writes = 0, frames = 0, bits = 0, i;
    reg [23:0] frame = 0;
    reg [15:0] last = 0;
    reg [31:0] readback;
    always @(negedge syncn) begin
        bits = 0;
        frame = 0;
    end
    always @(posedge sclk)
        if (!syncn) begin
            frame = {frame[22:0], mosi};
            bits++;
        end
    always @(posedge syncn)
        if (bits && dut.plllck) begin
            checks++;
            if (bits != 24 || frame[23:16] != 8'h30) $fatal(1, "top SPI format");
            frames++;
            last = frame[15:0];
            bits = 0;
        end
    task write(input [4:0] addr, input [31:0] value);
        begin
            @(negedge ac);
            awaddr = addr;
            wd = value;
            awv = 1;
            wv = 1;
            do @(posedge ac); while (!(awr && wr));
            @(negedge ac);
            awv = 0;
            wv = 0;
            wait (bv);
            @(negedge ac);
            writes++;
        end
    endtask
    task read(input [4:0] addr);
        begin
            @(negedge ac);
            araddr = addr;
            arv = 1;
            do @(posedge ac); while (!arr);
            @(negedge ac);
            arv = 0;
            wait (rv);
            readback = rd;
            @(negedge ac);
        end
    endtask
    initial begin
        repeat (5) @(negedge ac);
        resetn = 1;
        repeat (600) @(negedge ac);
        checks += 3;
        if (dut.cfg_200m !== 0 || dut.dyn_dac_value !== 16'd42580 || last !== 16'd42580)
            $fatal(1, "startup auto/no-ref/default policy");
        // Real template AXI writes, faster than a complete SPI frame. Intermediate
        // configurations may be sampled, final stable configuration must converge.
        for (i = 0; i < 96; i++) begin
            write(4, i[0] ? 16'ha55a : 16'h5aa5);
            write(0, i % 2);
            write(12, i % 4);
        end
        write(4, 16'hc33c);
        write(12, 3);
        write(0, 1);
        repeat (900) @(negedge ac);
        checks += 3;
        if (dut.cfg_200m !== {2'b11, 1'b1, 16'hc33c} || dut.dyn_dac_value !== 16'hc33c ||
            last !== 16'hc33c)
            $fatal(1, "manual/refsel/final SPI latest convergence");
        read(8);
        checks++;
        if (readback !== 32'hc33c) $fatal(1, "numeric CDC status read");
        read(16);
        checks++;
        if (readback !== 0) $fatal(1, "no-ref locked status");
        // AXI reset while 200M is stopped: CDC must not publish old config.
        dut.clkgen.run0 = 0;
        #20;
        resetn = 0;
        #23;
        resetn = 1;
        repeat (100) @(negedge ac);
        checks++;
        if (dut.status_axi !== 0) $fatal(1, "status stale with sample clock halted/reset");
        dut.clkgen.run0 = 1;
        repeat (900) @(negedge ac);
        checks += 3;
        if (dut.cfg_200m !== 0 || dut.dyn_dac_value !== 16'd42580 || last !== 16'd42580)
            $fatal(1, "reset reconvergence changed default policy");
        $display("PASS TOP checks=%0d AXI_writes=%0d frames=%0d default=42580", checks, writes,
                 frames);
        $finish;
    end
    initial begin
        #200000;
        $fatal(1, "timeout");
    end
endmodule
