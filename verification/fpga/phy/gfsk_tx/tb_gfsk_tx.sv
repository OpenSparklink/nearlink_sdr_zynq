// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_gfsk_tx;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, cfg_load = 0, start = 0;
    reg [12:0] cfg_bit_count = 0;
    reg s_valid = 0, s_bit = 0;
    wire s_ready, loaded, busy;
    wire m_valid, m_last;
    reg m_ready = 1;
    wire signed [15:0] m_i, m_q;
    wire [14:0] m_index;
    wire [31:0] reject_count, write_reject_count;
    reg start_flip = 1'b0;
    wire cfg_bank = 1'b0, start_bank = 1'b0;
    wire [1:0] start_rate = 0;
    wire abort_run = 1'b0;
    sle_phy_gfsk_tx #(.DUAL_BANK(1)) dut (.*);
    reg bits[0:4095];
    reg [31:0] reference[0:19999];
    integer cycles = 0, transactions = 0, got = 0, nsamples = 0;
    integer max_error = 0, max_gap = 0, last_accept = -1, checked_samples = 0;
    integer case_error = 0, ref_i, ref_q, di, dq;
    integer nbits, step;
    reg monitor = 0, check_gap = 1;
    reg held = 0;
    reg [47:0] held_data;
    reg [31:0] expected_rejects = 0, expected_writes = 0;
    reg [31:0] saved_rejects, saved_writes;

    always @(posedge clk) begin
        cycles = cycles + 1;
        if (held && !rst && !cancel) begin
            if (!m_valid || {m_i, m_q, m_last, m_index} !== held_data)
                $fatal(1, "output changed under backpressure");
        end
        held = m_valid && !m_ready && !rst && !cancel;
        held_data = {m_i, m_q, m_last, m_index};
        if (monitor && m_valid && m_ready) begin
            if (!busy || got >= nsamples || m_index !== got || m_last !== (got == nsamples - 1))
                $fatal(1, "output metadata index=%0d expected=%0d last=%0d", m_index, got, m_last);
            if ((^m_i) === 1'bx || (^m_q) === 1'bx) $fatal(1, "unknown IQ");
            ref_i = $signed(reference[got][31:16]);
            ref_q = $signed(reference[got][15:0]);
            di = $signed(m_i) - ref_i;
            if (di < 0) di = -di;
            dq = $signed(m_q) - ref_q;
            if (dq < 0) dq = -dq;
            if (di > 4 || dq > 4)
                $fatal(
                    1,
                    "IQ mismatch sample=%0d got=%0d,%0d expected=%0d,%0d error=%0d,%0d",
                    got,
                    m_i,
                    m_q,
                    ref_i,
                    ref_q,
                    di,
                    dq
                );
            if (di > max_error) max_error = di;
            if (dq > max_error) max_error = dq;
            if (di > case_error) case_error = di;
            if (dq > case_error) case_error = dq;
            if (check_gap && last_accept >= 0) begin
                if (cycles - last_accept > 7)
                    $fatal(1, "unstalled sample interval exceeded 7 clocks");
                if (cycles - last_accept > max_gap) max_gap = cycles - last_accept;
            end
            last_accept = cycles;
            got = got + 1;
            checked_samples = checked_samples + 1;
            if (m_last) transactions = transactions + 1;
        end
    end
    task tick;
        begin
            @(posedge clk);
            #1;
        end
    endtask
    task clear_drives;
        begin
            @(negedge clk);
            cfg_load = 0;
            start = 0;
            s_valid = 0;
            cancel = 0;
            #1;
        end
    endtask
    task configure(input integer count);
        begin
            clear_drives();
            cfg_load = 1;
            cfg_bit_count = count;
            tick();
            clear_drives();
        end
    endtask
    task launch;
        begin
            clear_drives();
            start = 1;
            got = 0;
            case_error = 0;
            last_accept = -1;
            monitor = 1;
            tick();
            if (!busy) $fatal(1, "complete frame start refused");
            clear_drives();
        end
    endtask
    task load_case(input integer len, input reg incomplete_probe);
        integer j;
        string bitfile, iqfile;
        begin
            bitfile = $sformatf("case%0d.bits", len);
            iqfile = $sformatf("case%0d.iq", len);
            nbits = 88 + len * 8;
            nsamples = nbits * 4 + 56;
            $readmemh(bitfile, bits, 0, nbits - 1);
            $readmemh(iqfile, reference, 0, nsamples - 1);
            configure(nbits);
            if (loaded || !s_ready) $fatal(1, "load not opened");
            for (j = 0; j < nbits; j = j + 1) begin
                if (incomplete_probe && j == nbits - 1) begin
                    clear_drives();
                    start = 1;
                    tick();
                    expected_rejects = expected_rejects + 1;
                    if (busy || loaded || reject_count !== expected_rejects)
                        $fatal(1, "incomplete start was not rejected");
                    clear_drives();
                end
                @(negedge clk);
                s_valid = 1;
                s_bit   = bits[j];
                #1;
                if (!s_ready) $fatal(1, "bit RAM write blocked");
                tick();
            end
            clear_drives();
            if (!loaded || s_ready) $fatal(1, "complete bit RAM not locked");
        end
    endtask
    task run_case(input integer len, input reg stress);
        begin
            load_case(len, len == 0);
            check_gap = !stress;
            launch();
            step = 0;
            while (busy) begin
                @(negedge clk);
                m_ready = !(stress && step % 17 < 4);
                s_valid = stress && step == 11;
                start = stress && step == 12;
                cfg_load = stress && step == 13;
                cfg_bit_count = 1;
                if (s_valid) expected_writes = expected_writes + 1;
                if (start || cfg_load) expected_rejects = expected_rejects + 1;
                tick();
                step = step + 1;
                if (step > 100000) $fatal(1, "transaction timeout");
            end
            clear_drives();
            m_ready = 1;
            monitor = 0;
            if (got != nsamples || m_valid || !loaded || reject_count !== expected_rejects ||
                write_reject_count !== expected_writes)
                $fatal(
                    1,
                    "end state/counts got=%0d exp=%0d reject=%0d exp=%0d write=%0d exp=%0d",
                    got,
                    nsamples,
                    reject_count,
                    expected_rejects,
                    write_reject_count,
                    expected_writes
                );
            $display("CASE payload=%0d samples=%0d max_abs_error=%0d stress=%0d", len, got,
                     case_error, stress);
        end
    endtask
    initial begin
        repeat (3) tick();
        @(negedge clk);
        rst = 0;
        configure(0);
        expected_rejects = 1;
        if (loaded || busy || s_ready || reject_count !== 1) $fatal(1, "invalid config accepted");
        run_case(0, 0);
        run_case(12, 1);
        // Replay the still-locked short frame, cancel with a held output.
        check_gap = 0;
        launch();
        while (got < 25) tick();
        @(negedge clk);
        m_ready = 0;
        while (!m_valid) tick();
        repeat (3) tick();
        saved_rejects = reject_count;
        saved_writes  = write_reject_count;
        @(negedge clk);
        cancel  = 1;
        m_ready = 1;
        #1;
        if (m_valid || s_ready) $fatal(1, "cancel did not suppress handshakes");
        tick();
        monitor = 0;
        if (busy || loaded || m_valid || reject_count !== saved_rejects ||
            write_reject_count !== saved_writes)
            $fatal(1, "cancel failed to flush or changed counters");
        clear_drives();
        run_case(255, 0);
        $display(
            "RESULT cycles=%0d transactions=%0d checked_samples=%0d max_abs_error=%0d max_unstalled_interval=%0d",
            cycles, transactions, checked_samples, max_error, max_gap);
        $display("PASS gfsk_tx");
        $finish;
    end
    initial begin
        #3000000;
        $fatal(1, "global timeout");
    end
endmodule
