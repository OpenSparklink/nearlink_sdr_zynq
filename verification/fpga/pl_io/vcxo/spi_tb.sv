// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module spi_tb;
    reg clk = 0, rst = 1;
    reg [15:0] data = 0;
    wire sclk, mosi, sync_n;
    ltc2630_spi dut (
        clk,
        rst,
        data,
        sclk,
        mosi,
        sync_n
    );
    always #2.5 clk = ~clk;
    integer
        cyc = 0,
        frames = 0,
        bits = 0,
        first = 0,
        prev = 0,
        start = 0,
        checks = 0,
        adversarial = 0,
        i;
  reg [15:0] sample_delay_one = 0, sample_delay_two = 0, accepted = 0, lastword = 0;
  reg [23:0] word = 0, expected = 0;
  reg accept;
  reg [15:0] expaccept;
  always @(posedge clk) begin
    cyc++;
    accept = !rst && (dut.state == 4'b0001) && dut.changed;
    expaccept = sample_delay_two;
    if (rst) begin
      sample_delay_one = 0;
      sample_delay_two = 0;
    end else begin
      sample_delay_two = sample_delay_one;
            sample_delay_one = data;
        end
        if (accept) begin
            expected = {8'h30, expaccept};
            accepted = expaccept;
            if (expaccept != data) adversarial++;
            #0.2;
            checks++;
            if (dut.last_data !== expaccept) $fatal(1, "last_data not same captured payload");
        end
    end
    always @(negedge sync_n) begin
        bits = 0;
        word = 0;
        start = cyc;
        prev = 0;
    end
    always @(posedge sclk)
        if (!sync_n) begin
            word = {word[22:0], mosi};
            bits++;
            checks++;
            if (prev == 0) begin
                if (cyc - start != 9) $fatal(1, "first edge timing");
            end
            else if (cyc - prev != 16) $fatal(1, "SCLK period");
            prev = cyc;
        end
    always @(posedge sync_n) begin
        if (!rst && bits) begin
            checks += 3;
            frames++;
            lastword = word[15:0];
            if (bits != 24 || cyc - start != 393 || word !== expected)
                $fatal(
                    1, "frame=%h expected=%h bits=%0d low=%0d", word, expected, bits, cyc - start
                );
        end
        bits = 0;
    end
    task stable(input [15:0] v);
        integer beforeframes;
        begin
            data = v;
            repeat (1000) @(negedge clk);
            checks++;
            if (lastword !== v) $fatal(1, "final stable missing %h/%h", lastword, v);
            beforeframes = frames;
            repeat (500) @(negedge clk);
            checks++;
            if (frames != beforeframes) $fatal(1, "unchanged value retransmitted");
        end
    endtask
    initial begin
        repeat (3) @(negedge clk);
        rst = 0;
        repeat (40) @(negedge clk);
        checks++;
        if (frames != 0) $fatal(1, "reset zero initial frame");
        // Every capture/compare/load relative phase, including data reverting to
        // last accepted while a changed snapshot is already pending.
        for (i = 0; i < 1800; i++) begin
            @(negedge clk);
            case (i % 3)
                0: data = 16'ha55a;
                1: data = 16'h5aa5;
                2: data = 16'h1234;
            endcase
        end
        stable(16'hffff);
        stable(16'h0000);
        stable(16'h8000);
        stable(16'h7fff);
        // Reset across pipeline, preamble, every bit and end phase.
        for (i = 0; i < 430; i++) begin
            @(negedge clk);
            rst = 1;
            repeat (2) @(negedge clk);
            data = 16'h1234;
            rst = 0;
            repeat (i + 1) @(negedge clk);
            rst = 1;
            repeat (2) @(negedge clk);
            checks++;
            if (sync_n !== 1 || sclk !== 0) $fatal(1, "reset outputs");
        end
        @(negedge clk);
        data = 16'h55aa;
        rst = 0;
        stable(16'h55aa);
        if (frames < 8 || adversarial < 2) $fatal(1, "insufficient snapshot-live counterexamples");
        $display("PASS SPI checks=%0d frames=%0d old_snapshot_vs_live=%0d reset_phases=430",
                 checks, frames, adversarial);
        $finish;
    end
    initial begin
        #1000000;
        $fatal(1, "timeout");
    end
endmodule
