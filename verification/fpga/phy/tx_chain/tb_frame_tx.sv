// SPDX-License-Identifier: AGPL-3.0-only
// verilog_format: off
`timescale 1ns/1ps
    // verilog_format: on
module tb_frame_tx;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, cfg_load = 0, cfg_connect = 1, cfg_crc32 = 0;
    // verilog_format: off
    wire cfg_ready;
    wire cfg_reject_event;
    // verilog_format: on
    reg [10:0] cfg_length=0;
    reg [6:0] cfg_seed=77;
    reg [23:0] cfg_lid=24'h66a275;
    reg [31:0] cfg_crc_init=32'ha91234ef;
    reg [19:0] cfg_info=0;
    reg s_valid = 0, start = 0, m_ready = 1;
    reg [7:0] s_byte = 0;
    wire s_ready, start_ready, loaded, busy, done, m_valid, m_bit, m_last;
    wire [14:0] m_index, frame_bit_count;
    wire [31:0] reject_count, write_reject_count;
    sle_phy_frame_tx_bits dut (.*);
    reg [7:0] payload[0:2047];
    reg expected[0:16471];
    integer cycles = 0, transactions = 0, total_bits = 0, got = 0, want = 0;
    integer fd, rc, case_no = 0, j, timeout, step;
    integer expected_rejects = 0, expected_writes = 0;
    string name;
    reg monitor = 0, held = 0;
    reg [16:0] held_data;
    always @(posedge clk) begin
        cycles = cycles + 1;
        if (held && !rst && !cancel && (!m_valid || {m_bit, m_last, m_index} !== held_data))
            $fatal(1, "held frame bit changed");
        held = m_valid && !m_ready && !rst && !cancel;
        held_data = {m_bit, m_last, m_index};
        if (monitor && m_valid && m_ready) begin
            if (got >= want || m_bit !== expected[got] || m_index !== got ||
                m_last !== (got == want - 1))
                $fatal(
                    1,
                    "%s mismatch index=%0d expected_index=%0d bit=%0d expected_bit=%0d last=%0d",
                    name,
                    m_index,
                    got,
                    m_bit,
                    expected[got],
                    m_last
                );
            got = got + 1;
            total_bits = total_bits + 1;
            if (m_last) transactions = transactions + 1;
        end
    end
    task tick;
        begin
            @(posedge clk);
            #1;
        end
    endtask
    task idle_drive;
        begin
            @(negedge clk);
            cfg_load = 0;
            start = 0;
            s_valid = 0;
            cancel = 0;
            #1;
        end
    endtask
    task configure;
        begin
            idle_drive();
            cfg_load = 1;
            tick();
            idle_drive();
        end
    endtask
    task reject_config;
        begin
            configure();
            expected_rejects = expected_rejects + 1;
            if (reject_count !== expected_rejects || loaded || s_ready || start_ready)
                $fatal(1, "bad descriptor not rejected");
        end
    endtask
    task preload;
        begin
            configure();
            for (j = 0; j < cfg_length; j = j + 1) begin
                @(negedge clk);
                s_valid = 1;
                s_byte = payload[j];
                #1;
                if (!s_ready) $fatal(1, "unexpected payload stall");
                tick();
            end
            idle_drive();
            timeout = 0;
            while (!loaded && timeout < 70) begin
                tick();
                timeout = timeout + 1;
            end
            if (!loaded || !start_ready || frame_bit_count !== want)
                $fatal(
                    1,
                    "%s not prepared: loaded=%0d bits=%0d expected=%0d",
                    name,
                    loaded,
                    frame_bit_count,
                    want
                );
        end
    endtask
    task launch;
        begin
            idle_drive();
            start = 1;
            monitor = 1;
            got = 0;
            tick();
            idle_drive();
            if (!busy) $fatal(1, "start failed");
        end
    endtask
    initial begin
        repeat (3) tick();
        @(negedge clk);
        rst = 0;
        // Nonempty zero length, empty with length, inconsistent length.
        cfg_info = 0;
        reject_config();
        cfg_length = 1;
        cfg_info = 4 | (1 << 9);
        reject_config();
        cfg_info = (2 << 9);
        reject_config();
        // The broadcast-producing LID cannot be used for A2.
        cfg_lid = 24'hffffff;
        cfg_info = (1 << 9);
        configure();
        repeat (60) tick();
        expected_rejects = expected_rejects + 1;
        if (loaded || s_ready || reject_count !== expected_rejects)
            $fatal(1, "invalid sync accepted");
        idle_drive();
        start = 1;
        tick();
        idle_drive();
        expected_rejects = expected_rejects + 1;
        if (busy || reject_count !== expected_rejects) $fatal(1, "incomplete start accepted");
        fd = $fopen("cases.txt", "r");
        if (!fd) $fatal(1, "missing cases");
        rc = $fscanf(
            fd,
            "%s %d %d %h %h %h %d %h %d\n",
            name,
            cfg_connect,
            cfg_length,
            cfg_info,
            cfg_seed,
            cfg_lid,
            cfg_crc32,
            cfg_crc_init,
            want
        );
        while (rc == 9) begin
            $readmemh({name, ".bits"}, expected, 0, want - 1);
            if (cfg_length != 0) $readmemh({name, ".payload"}, payload, 0, cfg_length - 1);
            preload();
            launch();
            if (case_no == 4) begin
                while (got < 30) tick();
                @(negedge clk);
                m_ready = 0;
                repeat (2) tick();
                @(negedge clk);
                cancel = 1;
                m_ready = 1;
                #1;
                if (m_valid || s_ready || start_ready) $fatal(1, "cancel handshake leak");
                tick();
                monitor = 0;
                if (busy || loaded || m_valid) $fatal(1, "cancel did not flush");
                idle_drive();
                preload();
                launch();
            end
            step = 0;
            while (busy) begin
                @(negedge clk);
                m_ready = !(case_no == 4 && step % 13 < 3);
                s_valid = case_no == 4 && step == 10;
                start = case_no == 4 && step == 11;
                cfg_load = case_no == 4 && step == 12;
                if (s_valid) expected_writes = expected_writes + 1;
                if (start || cfg_load) expected_rejects = expected_rejects + 1;
                tick();
                step = step + 1;
                if (step > 40000) $fatal(1, "frame timeout");
            end
            if (!done || loaded || got != want || reject_count !== expected_rejects ||
                write_reject_count !== expected_writes)
                $fatal(1, "end frame/count mismatch");
            idle_drive();
            monitor = 0;
            m_ready = 1;
            $display("CASE %s bits=%0d PASS", name, got);
            case_no = case_no + 1;
            rc = $fscanf(
                fd,
                "%s %d %d %h %h %h %d %h %d\n",
                name,
                cfg_connect,
                cfg_length,
                cfg_info,
                cfg_seed,
                cfg_lid,
                cfg_crc32,
                cfg_crc_init,
                want
            );
        end
        if (case_no != 8) $fatal(1, "missing frame cases");
        $fclose(fd);
        $display("RESULT frame_tx cycles=%0d transactions=%0d bits=%0d", cycles, transactions,
                 total_bits);
        $display("PASS frame_tx");
        $finish;
    end
    initial begin
        #2000000;
        $fatal(1, "timeout");
    end
endmodule
