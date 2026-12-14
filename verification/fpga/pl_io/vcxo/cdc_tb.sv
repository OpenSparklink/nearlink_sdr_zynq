// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns/1ps
module cdc_tb;
    parameter integer AP = 10, SP = 5;
    reg ac = 0, sc = 0, arun = 1, srun = 1, rst = 1;
    always #(AP / 2.0)
        if (arun)
            ac = ~ac;
        else
            ac = 0;
    always #(SP / 2.0)
        if (srun)
            sc = ~sc;
        else
            sc = 0;
    reg [18:0] cfg = 0;
    reg [16:0] stat = 0;
    wire [18:0] cout;
    wire [16:0] sout;
    pl_io_vcxo_cdc dut(ac, sc, rst, 1'b1, cfg, cout, stat, sout);
    integer checks = 0, transfers = 0, i;
    reg randomize = 0;
    reg [18:0] cexpected, cheld;
    reg [16:0] sexpected, sheld;
    reg ctoken, stoken, cbusy, sbusy;
    always @(negedge ac)
        if (randomize)
            cfg = ~cfg;
    always @(negedge sc)
        if (randomize)
            stat = ~stat;
    always @(posedge sc) begin
        ctoken = dut.i_config.d_xfer_toggle_s;
        cexpected = dut.i_config.up_xfer_data;
        #0.2;
        if (!dut.sample_joined) begin
            checks++;
            if (cout !== 0)
                $fatal(1, "config visible before ready");
        end
        else if (ctoken) begin
            checks++;
            transfers++;
            if (cout !== cexpected)
                $fatal(1, "config torn/stale");
        end
    end
    always @(posedge ac) begin
        stoken = dut.i_status.d_xfer_toggle_s;
        sexpected = dut.i_status.up_xfer_data;
        #0.2;
        if (!dut.axi_joined) begin
            checks++;
            if (sout !== 0)
                $fatal(1, "status visible before ready");
        end
        else if (stoken) begin
            checks++;
            transfers++;
            if (sout !== sexpected)
                $fatal(1, "status torn/stale");
        end
    end
    task converge;
        begin
            randomize = 0;
            cfg = 19'h6a55a;
            stat = 17'h1a55a;
            repeat (360)
                @(negedge ac);
            checks += 2;
            if (cout !== cfg || sout !== stat)
                $fatal(1, "final state did not converge cfg=%h/%h stat=%h/%h", cout, cfg, sout,
                    stat);
            cfg = 19'h155a5;
            stat = 17'h05aa5;
            repeat (360)
                @(negedge ac);
            checks += 2;
            if (cout !== cfg || sout !== stat)
                $fatal(1, "complement stable value torn/accumulated");
        end
    endtask
    initial begin
        #31;
        rst = 0;
        converge;
        // Every source polling count and synchronizer phase, with complementary bits.
        for (i = 0; i < 128; i++) begin
            randomize = 1;
            repeat (i + 1)
                @(negedge ac);
            rst = 1;
            #1;
            checks += 2;
            if (cout !== 0 || sout !== 0)
                $fatal(1, "async reset destination not zero");
            #13;
            rst = 0;
            converge;
        end
        // Halt each domain, assert and release reset while halted. Old source
        // registers cannot synchronously reset until restart; destination must wait.
        for (i = 0; i < 2; i++) begin
            randomize = 1;
            repeat (73)
                @(negedge ac);
            if (i == 0)
                arun = 0;
            else
                srun = 0;
            #23;
            rst = 1;
            cfg = 19'h12345;
            stat = 17'h12345;
            randomize = 0;
            #17;
            rst = 0;
            #800;
            checks += 2;
            if (cout !== 0 || sout !== 0)
                $fatal(1, "stopped source replayed old token after reset release");
            arun = 1;
            srun = 1;
            converge;
        end
        // Halt without reset: published bundle must be held despite live updates.
        for (i = 0; i < 2; i++) begin
            randomize = 1;
            repeat (17)
                @(negedge ac);
            if (i == 0)
                arun = 0;
            else
                srun = 0;
            #500;
            cheld = dut.i_config.up_xfer_data;
            sheld = dut.i_status.up_xfer_data;
            #500;
            checks += 2;
            if (cheld !== dut.i_config.up_xfer_data || sheld !== dut.i_status.up_xfer_data)
                $fatal(1, "inflight bundle changed during stopped receiver");
            arun = 1;
            srun = 1;
            converge;
        end
        if (transfers < 128)
            $fatal(1, "insufficient transfers");
        $display("PASS CDC AP=%0d SP=%0d checks=%0d transfers=%0d reset_phases=128", AP, SP,
            checks, transfers);
        $finish;
    end
    initial begin
        #2000000;
        $fatal(1, "timeout");
    end
endmodule
