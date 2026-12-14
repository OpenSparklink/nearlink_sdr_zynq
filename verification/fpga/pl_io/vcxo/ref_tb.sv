// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module ref_tb;
    reg clk = 0, refclk = 0, rst = 1, rx = 0;
    always #2.5 clk = ~clk;
    always #12.5 refclk = ~refclk;
    wire locked, r10, pps;
    wire [15:0] dyn;
    wire sclk, mosi, syncn;
    b205_ref_pll dut (
        .reset(rst),
        .clk(clk),
        .refclk(refclk),
        .ref_x(rx),
        .locked(locked),
        .ref_is_10M(r10),
        .ref_is_pps(pps),
        .dac_mode(1'b0),
        .dac_dft(16'd42580),
        .dac_user_set_value(16'd0),
        .dyn_dac(dyn),
        .sclk(sclk),
        .mosi(mosi),
        .sync_n(syncn)
    );
    reg div = 0;
    reg [3:0] sx = 0, sc = 0;
    always @(posedge refclk) div <= ~div;
    always @(posedge clk) begin
        sx <= {sx[2:0], rx};
        sc <= {sc[2:0], div};
    end
    integer checks = 0, i;
    always @(negedge clk) begin
        checks += 2;
        if (dut.ref_rising !== (sx[3:2] == 2'b01) || dut.refclk_rising !== (sc[3:2] == 2'b01))
            $fatal(1, "reference four-stage edge latency changed");
    end
    initial begin
        // The baseline refclk_div has no reset or initial value. Initialize it only
        // in this functional fixture; no such init is added to production RTL.
        dut.refclk_div = 0;
        dut.refsmp_sync = 0;
        dut.refsmp_history = 0;
        dut.refclksmp_sync = 0;
        dut.refclksmp_history = 0;
        #30;
        rst = 0;
        for (i = 0; i < 2000; i++) begin
            #7;
            rx = ~rx;
        end
        repeat (20) @(negedge clk);
        $display("PASS REF checks=%0d original_four_stage_latency", checks);
        $finish;
    end
endmodule
