// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_wave_capacity;
    parameter integer MAX_BITS = 4096;
    parameter integer N_BITS = 184;
    localparam integer CW = $clog2(MAX_BITS + 1);
    localparam integer SW = $clog2(4 * (MAX_BITS + 10) + 17);
    localparam integer NS = 4 * N_BITS + 56;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, cfg_load = 0, start = 0, s_valid = 0, s_bit = 0, m_ready = 1;
    reg [CW-1:0] cfg_bit_count = 0;
    wire s_ready, loaded, busy, m_valid, m_last;
    wire signed [15:0] m_i, m_q;
    wire [SW-1:0] m_index;
    wire [31:0] reject_count, write_reject_count;
    reg start_flip = 1'b0;
    reg cfg_bank = 1'b0;
    wire start_bank = 1'b0;
    wire [1:0] start_rate = 0;
    wire abort_run = 1'b0;
    sle_phy_gfsk_tx #(
        .MAX_BITS (MAX_BITS),
        .DUAL_BANK(1)
    ) dut (
        .*
    );
    reg bits[0:N_BITS-1];
    reg [31:0] reference[0:NS-1];
    integer cycles = 0, got = 0, max_error = 0, max_gap = 0, last_cycle = -1, j, di, dq;
    reg monitor = 0;
    always @(posedge clk) begin
        cycles = cycles + 1;
        if (monitor && m_valid && m_ready) begin
            if (!busy || got >= NS || m_index !== got || m_last !== (got == NS - 1))
                $fatal(1, "wave index/length mismatch index=%0d expected=%0d", m_index, got);
            if ((^m_i) === 1'bx || (^m_q) === 1'bx) $fatal(1, "unknown IQ");
            di = $signed(m_i) - $signed(reference[got][31:16]);
            if (di < 0) di = -di;
            dq = $signed(m_q) - $signed(reference[got][15:0]);
            if (dq < 0) dq = -dq;
            if (di > 4 || dq > 4) $fatal(1, "wave mismatch at %0d error=%0d,%0d", got, di, dq);
            if (di > max_error) max_error = di;
            if (dq > max_error) max_error = dq;
            if (last_cycle >= 0) begin
                if (cycles - last_cycle > 7) $fatal(1, "sample interval >7");
                if (cycles - last_cycle > max_gap) max_gap = cycles - last_cycle;
            end
            last_cycle = cycles;
            got = got + 1;
        end
    end
    task tick;
        begin
            @(posedge clk);
            #1;
        end
    endtask
    initial begin
        if (MAX_BITS == 4096) begin
            $readmemh("wave_default.bits", bits);
            $readmemh("wave_default.iq", reference);
        end else begin
            $readmemh("wave_long.bits", bits);
            $readmemh("wave_long.iq", reference);
        end
        repeat (3) tick();
        @(negedge clk);
        rst = 0;
        // Loading an inverted copy in the other bank must not overwrite
        // either the first 16K bits or the CRC at the end of bank zero.
        for (integer bank = 0; bank < 2; bank = bank + 1) begin
            cfg_bank = bank;
            cfg_load = 1;
            cfg_bit_count = N_BITS;
            tick();
            @(negedge clk);
            cfg_load = 0;
            for (j = 0; j < N_BITS; j = j + 1) begin
                @(negedge clk);
                s_valid = 1;
                s_bit   = bits[j] ^ cfg_bank;
                #1;
                if (!s_ready) $fatal(1, "wave load stall");
                tick();
            end
            @(negedge clk);
            s_valid = 0;
            #1;
            if (!loaded) $fatal(1, "wave not loaded");
        end
        start   = 1;
        monitor = 1;
        tick();
        @(negedge clk);
        start = 0;
        while (busy) tick();
        if (got != NS || reject_count != 0 || write_reject_count != 0) $fatal(1, "bad end/count");
        $display("RESULT wave cycles=%0d samples=%0d max_error=%0d max_gap=%0d", cycles, got,
                 max_error, max_gap);
        $display("PASS wave");
        $finish;
    end
    initial begin
        #10000000;
        $fatal(1, "timeout");
    end
endmodule
