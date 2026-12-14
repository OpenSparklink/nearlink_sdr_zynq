// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_sec_ccm #(
    parameter integer CAPACITY = 251
);
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, load_begin = 0, decrypt = 0, in_valid = 0, start = 0;
    reg consume = 0, out_ready = 0;
    reg finish_valid = 0, finish_ok = 0;
    wire finish_ready;
    reg [10:0] length = 0;
    reg [63:0] operation_id = 0;
    reg [127:0] key = 0;
    reg [103:0] nonce = 0;
    reg [31:0] expected_tag = 0;
    reg [7:0] in_data = 0;
    wire load_ready, in_ready, start_ready, reject, result_valid, out_valid, out_last, clear_done,
        quiescent;
    wire [1:0] reject_reason, result_status;
    wire [63:0] reject_id, result_id;
    wire [10:0] result_length;
    wire [31:0] result_tag;
    wire [ 7:0] out_data;
    // Shared-wrapper taps are intentionally unused by this public-port test.
    sle_sec_ccm #(
        .CAPACITY(CAPACITY),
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
    reg [7:0] vector_mem[0:4118];
    reg [127:0] vector_key;
    reg [103:0] vector_nonce;
    reg [31:0] vector_tag;
    string vector_path;
    integer n, cycles = 0, checks = 0, start_cycle, elapsed, enc_cycles, dec_cycles;
    integer i, j, seen, stall_cycle;
    reg [7:0] held_byte;
    reg held_last;
    always @(posedge clk) cycles = cycles + 1;
    initial begin
        #10000000;
        $fatal(1, "CCM watchdog");
    end

    task tick;
        begin
            @(posedge clk);
            #1;
        end
    endtask
    task ck(input bit good, input string why);
        begin
            checks = checks + 1;
            if (!good) $fatal(1, "CCM %s cycle=%0d", why, cycles);
        end
    endtask
    wire key_cleared;
    wire [7:0] redundant_key_byte;
    assign key_cleared = dut.serial_core.core.scrub == dut.serial_core.core.SCRUB_END &&
        {dut.serial_core.core.upstream.key.r0, dut.serial_core.core.upstream.key.r1,
         dut.serial_core.core.upstream.key.r2, dut.serial_core.core.upstream.key.r3,
         dut.serial_core.core.upstream.key.r4, dut.serial_core.core.upstream.key.r5,
         dut.serial_core.core.upstream.key.r6, dut.serial_core.core.upstream.key.r7,
         dut.serial_core.core.upstream.key.r8, dut.serial_core.core.upstream.key.r9,
         dut.serial_core.core.upstream.key.r10, dut.serial_core.core.upstream.key.r11,
         dut.serial_core.core.upstream.key.r12, dut.serial_core.core.upstream.key.r13,
         dut.serial_core.core.upstream.key.r14, dut.serial_core.core.upstream.key.r15} === 128'd0;
    assign redundant_key_byte = dut.serial_core.core.upstream.key.r_redun;
    reg [7:0] erased_redundant_byte;
    reg erased_reference_valid = 0;
    task zero_check(input bit all_memory);
        begin
            ck(
                dut.key_reg === 0 && dut.plain_block === 0 && dut.stream === 0 && dut.chain === 0 &&
                    dut.input_q === 0 && dut.aes_block === 0 && dut.nonce_reg === 0 &&
                    dut.tag_in === 0 && dut.tag_mask === 0,
                "transient secrets cleared");
            ck(key_cleared, "expanded key cleared, including serial scrub completion");
            if (erased_reference_valid)
                ck(redundant_key_byte === erased_redundant_byte,
                   "held key byte independent of prior key");
            erased_redundant_byte  = redundant_key_byte;
            erased_reference_valid = 1;
            ck(dut.core_result === 0, "AES data registers cleared");
            for (integer k = 0; k < CAPACITY; k = k + 1) begin
                ck(dut.input_mem[k] === 0, "input cleared");
                if (all_memory) ck(dut.output_mem[k] === 0, "private result cleared");
            end
        end
    endtask
    task begin_load(input bit dec, input bit bad);
        begin
            ck(load_ready, "load ready");
            decrypt = dec;
            length = n;
            key = vector_key;
            nonce = vector_nonce;
            expected_tag = vector_tag ^ (bad ? 32'h00000001 : 0);
            operation_id = 64'h12345678aabbccdd;
            load_begin = 1;
            tick();
            load_begin = 0;
            ck(!reject && !load_ready && in_ready, "accepted exclusive load");
            // Mutating external fields must not change the captured operation.
            key = 0;
            nonce = 0;
            expected_tag = 0;
            operation_id = 64'hffffffffffffffff;
        end
    endtask
    task fill_input(input bit dec);
        begin
            for (integer k = 0; k < n; k = k + 1) begin
                if (k % 11 == 0) begin
                    in_valid = 0;
                    tick();
                end
                ck(in_ready, "input ready");
                in_valid = 1;
                in_data  = vector_mem[33+(dec ? n : 0)+k];
                tick();
            end
            in_valid = 0;
            ck(!in_ready && start_ready, "complete immutable input");
        end
    endtask
    task launch;
        begin
            start = 1;
            tick();
            start = 0;
            start_cycle = cycles;
            ck(!reject && !start_ready && !load_ready, "start accepted");
        end
    endtask
    task await_result;
        begin
            elapsed = 0;
            // Host test termination only. The runner checks each core's exact
            // cycle contract separately; the existing core keeps its bound.
            while (!result_valid && elapsed < 60000) begin
                ck(!out_valid && out_data === 0, "no pre-authentication byte exposure");
                tick();
                elapsed = elapsed + 1;
            end
            ck(result_valid, "bounded result");
            elapsed = cycles - start_cycle;
            ck(result_id === 64'h12345678aabbccdd && result_length == n, "operation binding");
            ck(!load_ready && !in_ready && !start_ready, "sealed object immutable");
        end
    endtask
    task release_result;
        begin
            consume = 1;
            tick();
            consume = 0;
            ck(!result_valid && !out_valid && !load_ready, "consume starts clear");
            for (integer k = 0; k < CAPACITY; k = k + 1) tick();
            ck(load_ready && clear_done, "bounded consume clear");
            zero_check(1);
        end
    endtask
    task check_result(input bit dec, input bit bad);
        begin
            ck(result_status == (bad ? 1 : 0), "MIC status");
            zero_check(bad);
            if (bad) begin
                ck(!out_valid && out_data === 0 && result_tag === 0, "failed MIC hidden");
                repeat (7) begin
                    tick();
                    ck(result_valid && !out_valid, "persistent failure");
                end
            end else begin
                ck(result_tag === vector_tag, "Mbed TLS tag");
                out_ready = 0;
                repeat (7) tick();
                ck(out_valid, "sealed first byte");
                held_byte = out_data;
                held_last = out_last;
                repeat (13) begin
                    tick();
                    ck(
                        out_valid && out_data === held_byte && out_last === held_last &&
                            result_tag === vector_tag && result_valid,
                        "stable stalled result");
                end
                seen = 0;
                stall_cycle = 0;
                while (seen < n && stall_cycle < 4 * n + 30) begin
                    out_ready = (stall_cycle % 5 != 0);
                    if (out_valid && out_ready) begin
                        ck(out_data === vector_mem[33+(dec ? 0 : n)+seen], "Mbed TLS byte");
                        ck(out_last == (seen == n - 1), "last byte");
                        seen = seen + 1;
                    end
                    tick();
                    stall_cycle = stall_cycle + 1;
                end
                ck(seen == n, "bounded ready-qualified drain");
                out_ready = 0;
                repeat (5) tick();
                ck(result_valid && !out_valid, "metadata persists after drain");
            end
            release_result();
        end
    endtask
    task cancel_check;
        begin
            cancel = 1;
            tick();
            cancel = 0;
            ck(!out_valid && !result_valid, "cancel masks bytes immediately");
            for (integer k = 0; k < CAPACITY; k = k + 1) tick();
            ck(result_valid && result_status == 2 && clear_done, "bounded cancelled result");
            ck(result_id === 64'h12345678aabbccdd, "cancel identity");
            zero_check(1);
            release_result();
        end
    endtask

    // Edge-to-edge intervals with continuous input and output readiness.  The
    // next available edge is the first edge at which a new load may be accepted.
    task measure_unstalled(input bit dec);
        integer begin_edge, start_edge, result_edge, last_edge, consume_edge, ready_edge;
        begin
            begin_load(dec, 0);
            begin_edge = cycles;
            for (integer k = 0; k < n; k = k + 1) begin
                ck(in_ready, "unstalled input ready");
                in_valid = 1;
                in_data  = vector_mem[33+(dec ? n : 0)+k];
                tick();
            end
            in_valid = 0;
            ck(start_ready, "unstalled start ready");
            launch();
            start_edge = cycles;
            await_result();
            result_edge = cycles;
            ck(result_status == 0 && result_tag === vector_tag, "unstalled MIC");
            out_ready = 1;
            tick();  // synchronous output prefetch
            for (integer k = 0; k < n; k = k + 1) begin
                ck(out_valid && out_data === vector_mem[33+(dec ? 0 : n)+k], "unstalled byte");
                ck(out_last == (k == n - 1), "unstalled last");
                tick();
            end
            last_edge = cycles;
            out_ready = 0;
            ck(result_valid && !out_valid, "unstalled drained");
            consume = 1;
            tick();
            consume = 0;
            consume_edge = cycles;
            ck(!load_ready && !result_valid, "unstalled clear started");
            while (!load_ready && cycles - consume_edge <= CAPACITY) tick();
            ck(load_ready && clear_done, "unstalled clear completed");
            ready_edge = cycles;
            ck(load_ready, "next load edge available");
            tick();
            ck(
                start_edge - begin_edge == n + 1 && last_edge - result_edge == n + 1 &&
                    ready_edge - consume_edge == CAPACITY && cycles - begin_edge ==
                    (n + 1) + (result_edge - start_edge) + (n + 1) + 1 + CAPACITY + 1,
                "unstalled edge intervals");
            $display(
                "CCM_TRANSFER capacity=%0d length=%0d decrypt=%0d load_start=%0d result_last=%0d consume_ready=%0d total_next=%0d processing=%0d",
                CAPACITY, n, dec, start_edge - begin_edge, last_edge - result_edge,
                ready_edge - consume_edge, cycles - begin_edge, result_edge - start_edge);
        end
    endtask

    initial begin
        if (!$value$plusargs("length=%d", n) || !$value$plusargs("vector=%s", vector_path))
            $fatal(1, "CCM requires +length and +vector");
        ck(n >= 1 && n <= CAPACITY, "vector fits capacity");
        $readmemh(vector_path, vector_mem, 0, 32 + 2 * n);
        vector_key   = 0;
        vector_nonce = 0;
        vector_tag   = 0;
        for (i = 0; i < 16; i = i + 1) vector_key = {vector_key[119:0], vector_mem[i]};
        for (i = 0; i < 13; i = i + 1) vector_nonce = {vector_nonce[95:0], vector_mem[16+i]};
        for (i = 0; i < 4; i = i + 1) vector_tag = {vector_tag[23:0], vector_mem[29+i]};
        repeat (3) tick();
        rst = 0;
        repeat (CAPACITY) tick();
        ck(load_ready && clear_done, "reset clear bound");
        zero_check(1);
        begin_load(0, 0);
        start = 1;
        tick();
        start = 0;
        ck(reject && reject_reason == 3 && in_ready, "partial start rejected");
        fill_input(0);
        launch();
        load_begin = 1;
        tick();
        load_begin = 0;
        ck(reject && reject_reason == 1 && reject_id === operation_id, "overlap rejected");
        await_result();
        enc_cycles = elapsed;
        check_result(0, 0);
        begin_load(1, 0);
        fill_input(1);
        launch();
        await_result();
        dec_cycles = elapsed;
        check_result(1, 0);
        begin_load(1, 1);
        fill_input(1);
        launch();
        await_result();
        ck(elapsed == dec_cycles && enc_cycles == dec_cycles, "constant processing schedule");
        check_result(1, 1);
        if (n == 17) begin
            // Invalid lengths cannot occupy a result slot.
            for (j = 0; j < 3; j = j + 1) begin
                length = (j == 0 ? 0 : j == 1 ? CAPACITY + 1 : 2047);
                load_begin = 1;
                tick();
                load_begin = 0;
                ck(reject && reject_reason == 2 && load_ready, "invalid length rejected");
            end
            begin_load(0, 0);
            in_valid = 1;
            in_data  = 8'ha5;
            tick();
            in_valid = 0;
            cancel_check();
            begin_load(1, 0);
            fill_input(1);
            launch();
            repeat (1100) tick();
            ck(dut.output_mem[0] === vector_mem[33] && !result_valid,
               "private plaintext before cancel");
            cancel_check();
            begin_load(1, 0);
            fill_input(1);
            launch();
            await_result();
            repeat (5) tick();
            cancel_check();
            begin_load(1, 0);
            fill_input(1);
            launch();
            repeat (1100) tick();
            ck(dut.output_mem[0] === vector_mem[33] && !result_valid,
               "private plaintext before reset");
            rst = 1;
            tick();
            rst = 0;
            repeat (CAPACITY) tick();
            ck(load_ready && !result_valid && clear_done, "reset abandons in-flight result");
            zero_check(1);
            // A fresh operation after reset verifies no stale result/key reuse.
            begin_load(1, 0);
            fill_input(1);
            launch();
            await_result();
            check_result(1, 0);
        end
        measure_unstalled(0);
        measure_unstalled(1);
        $display(
            "CCM_PASS capacity=%0d length=%0d encrypt_cycles=%0d decrypt_cycles=%0d clear_cycles=%0d checks=%0d",
            CAPACITY, n, enc_cycles, dec_cycles, CAPACITY, checks);
        $finish;
    end
endmodule

