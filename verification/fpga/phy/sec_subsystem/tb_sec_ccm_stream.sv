// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
// Streaming actual-core test. Arrival cadence is digital only, not an RF PHY.
module tb_sec_ccm_stream #(
    parameter integer CAPACITY = 251
);
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, load_begin = 0, decrypt = 1, in_valid = 0, start = 0;
    reg finish_valid = 0, finish_ok = 0, consume = 0, out_ready = 0;
    reg [ 10:0] length = 0;
    reg [ 63:0] operation_id = 0;
    reg [127:0] key = 0;
    reg [103:0] nonce = 0;
    reg [ 31:0] expected_tag = 0;
    reg [  7:0] in_data = 0;
    wire load_ready, in_ready, start_ready, finish_ready, reject, result_valid, out_valid, out_last,
        clear_done, quiescent;
    wire [1:0] reject_reason, result_status;
    wire [63:0] reject_id, result_id;
    wire [10:0] result_length;
    wire [31:0] result_tag;
    wire [ 7:0] out_data;
    sle_sec_ccm #(
        .CAPACITY(CAPACITY),
        .STREAM_INPUT(1),
        .AES8(1)
    ) dut (
        .ccm_aes_request(),
        .ccm_aes_reply(131'd0),
        .aes_reset(1'b0),
        .fast_clk(clk),
        .sealed_tap(),
        .out_held_tap(),
        .out_last_tap(),
        .out_byte_tap(),
        .tag_tap(),
        .*
    );
    reg [7:0] v[0:4118];
    reg [127:0] vk;
    reg [103:0] vn;
    reg [31:0] vt;
    string path;
    integer
        n,
        period,
        crcbytes,
        cycles = 0,
        checks = 0,
        last_edge,
        finish_edge,
        result_edge,
        drain_edge,
        ready_edge;
    integer i, k, bound;
    always @(posedge clk) cycles = cycles + 1;
    task tick;
        begin
            @(posedge clk);
            #1;
        end
    endtask
    task ck(input bit good, input string msg);
        begin
            checks = checks + 1;
            if (!good) $fatal(1, "stream %s cycle=%0d", msg, cycles);
        end
    endtask
    task hidden;
        begin
            ck(!result_valid && !out_valid && out_data === 0 && result_tag === 0,
               "no early publication");
        end
    endtask
    task begin_job;
        begin
            ck(load_ready, "ready before job");
            length = n;
            key = vk;
            nonce = vn;
            operation_id = 64'h12345678aabbccdd;
            expected_tag = 32'hdeadbeef;
            load_begin = 1;
            tick();
            load_begin = 0;
            key = 0;
            nonce = 0;
            operation_id = 0;
            expected_tag = 0;
            #1;
            ck(start_ready, "early start ready");
            start = 1;
            tick();
            start = 0;
            ck(!reject && in_ready, "early start accepted");
        end
    endtask
    task clear_job;
        begin
            consume = 1;
            tick();
            consume = 0;
            repeat (CAPACITY) tick();
            ck(load_ready && clear_done, "reuse after clear");
        end
    endtask
    task run_job(input bit dec, input integer mode);
        integer wait_count, seen;
        begin
            decrypt = dec;
            begin_job();
            for (integer b = 0; b < n; b = b + 1) begin
                if (b != 0)
                    repeat (period - 1) begin
                        tick();
                        hidden();
                    end
                ck(in_ready, "stream input ready");
                in_valid = 1;
                in_data  = v[33+(dec ? n : 0)+b];
                tick();
                in_valid = 0;
                hidden();
            end
            last_edge = cycles;
            ck(!in_ready && finish_ready, "complete input permits finish");
            repeat ((4 + crcbytes) * period) begin
                tick();
                hidden();
            end
            expected_tag = vt ^ (mode == 1 ? 32'h1 : 0);
            finish_ok = (mode != 2);
            finish_valid = 1;
            tick();
            finish_valid = 0;
            finish_edge = cycles;
            expected_tag = 0;
            finish_ok = 0;
            ck(!finish_ready, "one finish per job");
            wait_count = 0;
            while (!result_valid && wait_count <= bound) begin
                hidden();
                tick();
                wait_count = wait_count + 1;
            end
            ck(result_valid && cycles - finish_edge <= bound, "bounded post-finish result");
            result_edge = cycles;
            ck(result_edge - finish_edge == CAPACITY + 1, "paced post-finish exact budget");
            ck(result_id == 64'h12345678aabbccdd && result_length == n, "latched identity");
            ck(result_status == (mode == 1 ? 1 : mode == 2 ? 3 : 0), "qualified status");
            if (mode == 0) begin
                ck(result_tag === vt, "actual late MIC");
                out_ready = 0;
                tick();
                ck(out_valid, "prefetch");
                if (n == 17 && period == 200)
                    repeat (3) begin
                        tick();
                        ck(out_valid && out_data === v[33+(dec ? 0 : n)], "output backpressure");
                    end
                out_ready = 1;
                seen = 0;
                while (seen < n) begin
                    ck(
                        out_valid && out_data === v[33+(dec?0 : n)+seen] &&
                            out_last == (seen == n - 1),
                        "plaintext output");
                    tick();
                    seen = seen + 1;
                end
                drain_edge = cycles;
                out_ready  = 0;
                ck(drain_edge - result_edge == n + 1 + ((n == 17 && period == 200) ? 3 : 0),
                   "output edge budget");
            end else begin
                ck(!out_valid && out_data === 0 && result_tag === 0, "failure hidden");
                drain_edge = cycles;
            end
            clear_job();
            ready_edge = cycles;
            $display(
                "CCM_STREAM capacity=%0d length=%0d period=%0d crc=%0d decrypt=%0d mode=%0d payload_result=%0d finish_result=%0d result_drain=%0d drain_ready=%0d checks=%0d",
                CAPACITY, n, period, crcbytes, dec, mode, result_edge - last_edge,
                result_edge - finish_edge, drain_edge - result_edge, ready_edge - drain_edge,
                checks);
        end
    endtask
    initial begin
        if (!$value$plusargs(
                "length=%d", n
            ) || !$value$plusargs(
                "period=%d", period
            ) || !$value$plusargs(
                "crc=%d", crcbytes
            ) || !$value$plusargs(
                "vector=%s", path
            ))
            $fatal(1, "missing args");
        bound = CAPACITY + 540 + 2 * n + 359 * ((n + 15) / 16) + 1;
        $readmemh(path, v, 0, 32 + 2 * n);
        vk = 0;
        vn = 0;
        vt = 0;
        for (i = 0; i < 16; i = i + 1) vk = {vk[119:0], v[i]};
        for (i = 0; i < 13; i = i + 1) vn = {vn[95:0], v[16+i]};
        for (i = 0; i < 4; i = i + 1) vt = {vt[23:0], v[29+i]};
        repeat (3) tick();
        rst = 0;
        repeat (CAPACITY) tick();
        ck(load_ready, "reset clear");
        run_job(1, 0);
        run_job(0, 0);
        if (n == 17 && period == 200) begin
            run_job(1, 1);
            run_job(1, 2);
            decrypt = 1;
            begin_job();
            in_valid = 1;
            in_data  = v[33+n];
            tick();
            in_valid = 0;
            finish_valid = 1;
            finish_ok = 1;
            expected_tag = vt;
            tick();
            ck(!finish_ready && !dut.finished, "truncated finish rejected");
            finish_valid = 0;
            cancel = 1;
            tick();
            cancel = 0;
            repeat (CAPACITY) tick();
            ck(result_valid && result_status == 2 && !out_valid, "truncated cancel");
            clear_job();
            begin_job();
            in_valid = 1;
            in_data  = v[33+n];
            tick();
            in_valid = 0;
            rst = 1;
            tick();
            rst = 0;
            repeat (CAPACITY) tick();
            ck(load_ready && !result_valid, "reset recovery");
            run_job(1, 0);
        end
        $display("CCM_STREAM_PASS capacity=%0d length=%0d period=%0d crc=%0d", CAPACITY, n, period,
                 crcbytes);
        $finish;
    end
endmodule
