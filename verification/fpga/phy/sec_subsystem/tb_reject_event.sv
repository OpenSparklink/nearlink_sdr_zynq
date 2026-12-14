// SPDX-License-Identifier: AGPL-3.0-only
// Framer rejection regression: accelerate diagnostics only; real BCH/check runs normally.
`timescale 1ns / 1ps
module tb_reject_event;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, load_begin = 0, s_valid = 0;
    reg connect_mode = 1;
    reg [10:0] length = 1;
    reg [19:0] info = 20'h200;
    wire loaded, config_reject, load_ready, prepared, fire_ready;
    wire [31:0] reject_count;
    integer seen = 0, cycles = 0, trials = 0;
    sle_phy_tx_frame_chain dut (
        .clk(clk),
        .rst(rst),
        .cancel(cancel),
        .load_begin(load_begin),
        .load_ready(load_ready),
        .load_connect(connect_mode),
        .load_length(length),
        .load_lid(24'hffffff),
        .load_white_seed(7'd77),
        .load_crc32(1'b0),
        .load_crc_init(32'h00555555),
        .load_info(info),
        .s_valid(s_valid),
        .s_byte(8'h5a),
        .loaded(loaded),
        .prepare(1'b0),
        .fire(1'b0),
        .fire_flip(1'b0),
        .m_ready(1'b1),
        .prepared(prepared),
        .fire_ready(fire_ready),
        .config_reject(config_reject),
        .reject_count(reject_count)
    );
    always @(posedge clk) begin
        cycles = cycles + 1;
        #2;
        if (config_reject) seen = seen + 1;
    end
    task setup(input integer saturation);
        begin
            @(negedge clk);
            rst = 1;
            cancel = 0;
            load_begin = 0;
            s_valid = 0;
            connect_mode = 1;
            length = 1;
            info = 20'h200;
            repeat (2) @(negedge clk);
            rst = 0;
            seen = 0;
            // Test-only counter state acceleration, never production hierarchy wiring.
            if (saturation != 0) dut.framer.reject_count = 32'hffffffff;
            if (saturation == 2) dut.reject_count = 32'hffffffff;
            load_begin = 1;
            #1;
            if (!load_ready) $fatal(1, "config request not admitted");
            @(negedge clk);
            load_begin = 0;
            s_valid = 1;
            @(negedge clk);
            s_valid = 0;
        end
    endtask
    task trial(input integer saturation);
        begin
            setup(saturation);
            repeat (65) @(negedge clk);
            if (loaded || prepared || fire_ready || seen != 1)
                $fatal(1, "lost rejection saturation=%0d pulses=%0d", saturation, seen);
            if (dut.framer.reject_count !== (saturation != 0 ? 32'hffffffff : 32'd1) ||
                reject_count !== (saturation == 2 ? 32'hffffffff : 32'd1))
                $fatal(1, "diagnostic count/event coupling");
            $display("CASE reject_event saturation=%0d pulses=%0d framer_count=%h wrapper_count=%h",
                     saturation, seen, dut.framer.reject_count, reject_count);
            trials = trials + 1;
        end
    endtask
    initial begin
        trial(0);
        trial(1);
        trial(2);
        // The same failed check is about to terminate, but a new admitted A1
        // config supersedes it on that edge. Do not attribute old failure to new load.
        setup(1);
        repeat (56) @(negedge clk);
        #1;
        if (!dut.framer.cfg_reject_event) $fatal(1, "replacement boundary not reached");
        connect_mode = 0;
        length = 0;
        info = 3;
        load_begin = 1;
        #1;
        if (dut.framer.cfg_reject_event)
            $fatal(1, "old failure not suppressed by accepted replacement");
        @(negedge clk);
        load_begin = 0;
        repeat (8) @(negedge clk);
        if (seen || !loaded || reject_count != 0)
            $fatal(1, "stale failure attributed to replacement");
        trials = trials + 1;
        setup(1);
        repeat (56) @(negedge clk);
        #1;
        if (!dut.framer.cfg_reject_event) $fatal(1, "cancel boundary not reached");
        cancel = 1;
        #1;
        if (dut.framer.cfg_reject_event) $fatal(1, "cancel failed to mask rejection event");
        @(negedge clk);
        cancel = 0;
        repeat (8) @(negedge clk);
        if (seen || loaded || prepared || fire_ready || reject_count != 0)
            $fatal(1, "cancel emitted stale terminal event");
        trials = trials + 1;
        $display("PASS reject_event cycles=%0d trials=%0d saturation_events=3 replacement_cancel=2",
                 cycles, trials);
        $finish;
    end
    initial begin
        #20000;
        $fatal(1, "timeout");
    end
endmodule
