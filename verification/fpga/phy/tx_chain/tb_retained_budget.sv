// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
// Reference chain regenerates the selected header and CRC for each transmission.
module tb_retained_budget;
    parameter integer DUAL_BANK = 0;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cancel = 0, ref_cancel = 0;
    reg lb = 0, rb = 0, sv = 0, prep = 0, rp = 0, fire = 0, rf = 0, flip = 0;
    reg conn = 1, wide = 0;
    reg load_bank = 0, fire_bank = 0;
    wire [ 1:0] prepared_banks;
    reg  [10:0] len = 1;
    reg  [19:0] info = 0;
    reg  [ 7:0] byte_data = 0;
    reg ready = 1, ref_loading = 0;
    wire lr, rr, sr, rs, loaded, rloaded, pr, rpr, prepared, rprepared, fr, rfr;
    wire busy, done, valid, last, rv, rlast;
    wire signed [15:0] mi, mq, ri, rq;
    wire [16:0] idx, ridx;
    wire [14:0] bits, rbits;
    wire reject;
    wire [31:0] rejects;
    integer cycles = 0;
    integer checked_samples = 0;
    always @(posedge clk) cycles <= cycles + 1;
    sle_phy_tx_frame_chain #(
        .RETAIN_PREPARED(1),
        .DUAL_BANK(DUAL_BANK)
    ) dut (
        .clk(clk),
        .rst(rst),
        .cancel(cancel),
        .abort_run(1'b0),
        .retain_prepared(1'b1),
        .load_begin(lb),
        .load_bank(load_bank),
        .load_ready(lr),
        .load_connect(conn),
        .load_length(len),
        .load_lid(conn ? 24'h66a275 : 24'hffffff),
        .load_white_seed(7'd77),
        .load_crc32(wide),
        .load_crc_init(conn ? 32'ha91234ef : 32'h00555555),
        .load_info(info),
        .s_valid(sv && lb == 0 && rb == 0 && !ref_loading),
        .s_ready(sr),
        .s_byte(byte_data),
        .loaded(loaded),
        .prepare(prep),
        .prepare_ready(pr),
        .fire(fire),
        .fire_bank(fire_bank),
        .fire_rate(2'd0),
        .fire_flip(flip),
        .fire_ready(fr),
        .prepared(prepared),
        .prepared_banks(prepared_banks),
        .busy(busy),
        .done(done),
        .m_valid(valid),
        .m_ready(ready),
        .m_i(mi),
        .m_q(mq),
        .m_last(last),
        .m_index(idx),
        .frame_bit_count(bits),
        .config_reject(reject),
        .reject_count(rejects)
    );
    sle_phy_tx_frame_chain ref_tx (
        .clk(clk),
        .rst(rst),
        .cancel(ref_cancel),
        .abort_run(1'b0),
        .retain_prepared(1'b0),
        .load_bank(1'b0),
        .fire_bank(1'b0),
        .fire_rate(2'd0),
        .load_begin(rb),
        .load_ready(rr),
        .load_connect(conn),
        .load_length(len),
        .load_lid(conn ? 24'h66a275 : 24'hffffff),
        .load_white_seed(7'd77),
        .load_crc32(wide),
        .load_crc_init(conn ? 32'ha91234ef : 32'h00555555),
        .load_info(info ^ (flip ? 20'h10 : 20'h0)),
        .s_valid(sv && ref_loading),
        .s_ready(rs),
        .s_byte(byte_data),
        .loaded(rloaded),
        .prepare(rp),
        .prepare_ready(rpr),
        .fire(rf),
        .fire_flip(1'b0),
        .fire_ready(rfr),
        .prepared(rprepared),
        .busy(),
        .done(),
        .m_valid(rv),
        .m_ready(ready),
        .m_i(ri),
        .m_q(rq),
        .m_last(rlast),
        .m_index(ridx),
        .frame_bit_count(rbits),
        .config_reject(),
        .reject_count()
    );
    function [7:0] payload(input integer a, input integer n);
        payload = (a * 37 + n * 3 + 11) & 255;
    endfunction
    task load_and_prepare(input bit reference);
        integer i, start, elapsed, want;
        begin
            ref_loading = reference;
            @(negedge clk);
            if (reference) begin
                if (!rr) $fatal(1, "ref load not ready");
                rb = 1;
            end else begin
                if (!lr) $fatal(1, "load not ready");
                lb = 1;
            end
            @(negedge clk);
            rb = 0;
            lb = 0;
            for (i = 0; i < len; i = i + 1) begin
                sv = 1;
                byte_data = payload(i, len);
                @(posedge clk);
                if (reference ? !rs : !sr) $fatal(1, "byte not accepted");
                @(negedge clk);
            end
            sv = 0;
            while (reference ? !rloaded : !loaded) @(negedge clk);
            if (reference ? !rpr : !pr) $fatal(1, "prepare not ready");
            if (reference) rp = 1;
            else prep = 1;
            @(posedge clk);
            start = cycles + 1;
            @(negedge clk);
            rp   = 0;
            prep = 0;
            while (reference ? !rprepared : !prepared) @(negedge clk);
            elapsed = cycles - start;
            want = (wide ? 96 : 88) + 8 * len + len + 3;
            if (elapsed != want)
                $fatal(
                    1,
                    "prepare budget length=%0d wide=%0d actual=%0d expected=%0d",
                    len,
                    wide,
                    elapsed,
                    want
                );
            if (!reference)
                $display("PREP length=%0d crc=%0d cycles=%0d", len, wide ? 32 : 24, elapsed);
            ref_loading = 0;
        end
    endtask
    task check_wire(input bit f);
        integer i;
        reg [6:0] white;
        reg [11:0] crc;
        reg b, expected_bit;
        begin
            if (bits != rbits) $fatal(1, "reference bit count");
            for (i = 0; i < bits; i = i + 1) begin
                expected_bit = i < 16384
                    ? dut.wave.bit_ram[(DUAL_BANK && fire_bank ? 16384 : 0)+i]
                    : dut.wave.tail_store.tail_ram[(DUAL_BANK && fire_bank ? 128 : 0)+i-16384];
                if (f && (i == 36 || (i >= 52 && i < 64 && ((12'ha25 >> (63 - i)) & 1))))
                    expected_bit = !expected_bit;
                b = i < 16384 ? ref_tx.wave.bit_ram[i] : ref_tx.wave.tail_store.tail_ram[i-16384];
                if (b !== expected_bit)
                    $fatal(1, "wire bit mismatch at %0d", i);
            end
            crc   = ref_tx.framer.sync_word[11:0];
            white = 7'd77;
            for (i = 32; i < 64; i = i + 1) begin
                b = ref_tx.wave.bit_ram[i] ^ white[6];
                white = {white[5:0], 1'b0} ^ (white[6] ? 7'h11 : 7'd0);
                if (i < 52) crc = {crc[10:0], 1'b0} ^ ((crc[11] ^ b) ? 12'h80f : 12'h000);
                else begin
                    if (b !== crc[11]) $fatal(1, "header CRC12 invalid at %0d", i);
                    crc = {crc[10:0], 1'b0};
                end
            end
        end
    endtask
    task transmit(input bit f, input bit perturb);
        integer start, first, count, stall, last_cycle;
        reg held;
        reg [49:0] held_data;
        begin
            flip = f;
            load_and_prepare(1);
            check_wire(f);
            @(negedge clk);
            if (!fr || !rfr) $fatal(1, "fire not ready");
            fire = 1;
            rf   = 1;
            @(posedge clk);
            start = cycles + 1;
            @(negedge clk);
            fire = 0;
            rf = 0;
            first = -1;
            count = 0;
            stall = 0;
            held = 0;
            while (!done) begin
                if (perturb && count > 10 && count < 16) ready = (cycles % 4 == 0);
                else ready = 1;
                if (perturb && count == 20 && !lb) lb = 1;
                else lb = 0;
                #1;
                if (valid !== rv || (valid && {mi, mq, last, idx} !== {ri, rq, rlast, ridx}))
                    $fatal(
                        1,
                        "wire mismatch flip=%0d sample=%0d dut=%h,%h ref=%h,%h",
                        f,
                        count,
                        mi,
                        mq,
                        ri,
                        rq
                    );
                if (valid && first < 0) first = cycles - start;
                if (held && (!valid || {mi, mq, last, idx} !== held_data))
                    $fatal(1, "stalled output changed");
                held = valid && !ready;
                held_data = {mi, mq, last, idx};
                if (held) stall = stall + 1;
                if (valid && ready) begin
                    if (idx !== count || last !== (count == 4 * ((wide ? 96 : 88) + 8 * len) + 55))
                        $fatal(1, "sample index/last");
                    count = count + 1;
                    if (last) last_cycle = cycles;
                end
                @(negedge clk);
            end
            lb = 0;
            ready = 1;
            if (first != 2) $fatal(1, "FIRE first valid actual=%0d", first);
            if (!prepared || !fr || cycles - last_cycle != 1)
                $fatal(1, "re-fire readiness latency=%0d", cycles - last_cycle);
            if (perturb && (!stall || !rejects)) $fatal(1, "missing stall/busy rejection");
            if (rprepared || rfr) $fatal(1, "default unexpectedly retains");
            $display("FIRE length=%0d crc=%0d flip=%0d first=%0d refire=%0d samples=%0d stalls=%0d",
                     len, wide ? 32 : 24, f, first, cycles - last_cycle, count, stall);
            checked_samples = checked_samples + count;
        end
    endtask
    task run_case(input integer n, input bit w);
        begin
            conn = 1;
            len  = n;
            wide = w;
            info = (n << 9) | 20'h06a;
            flip = 0;
            load_and_prepare(0);
            transmit(0, 1);
            transmit(1, 0);
            transmit(0, 0);
        end
    endtask
    initial begin
        repeat (3) @(negedge clk);
        rst = 0;
        if (DUAL_BANK) begin
            // Keep a short current and a long lookahead resident together.
            // Compare each selection to a fresh real framer/modulator, including
            // returning to the first bank after loading/replacing the second.
            conn = 1;
            len  = 1;
            wide = 0;
            info = (len << 9) | 20'h06a;
            load_and_prepare(0);
            load_bank = 1;
            fire_bank = 1;
            len = 2047;
            wide = 1;
            info = (len << 9) | 20'h06a;
            load_and_prepare(0);
            if (prepared_banks != 3) $fatal(1, "lookahead erased current");
            transmit(0, 1);
            transmit(1, 0);
            fire_bank = 0;
            len = 1;
            wide = 0;
            info = (len << 9) | 20'h06a;
            transmit(1, 0);
            transmit(0, 0);
            // Refill one physical slot while the other remains sealed.
            load_bank = 0;
            len = 255;
            wide = 1;
            info = (len << 9) | 20'h06a;
            load_and_prepare(0);
            transmit(0, 0);
            fire_bank = 1;
            len = 2047;
            info = (len << 9) | 20'h06a;
            transmit(0, 0);
            cancel = 1;
            @(negedge clk);
            cancel = 0;
            #1;
            if (prepared_banks || prepared || fr || busy) $fatal(1, "cancel retained dual bank");
            $display("PASS dual_bank_retained samples=%0d", checked_samples);
            $finish;
        end
        run_case(1, 0);
        run_case(255, 1);
        run_case(2047, 0);
        run_case(2047, 1);
        // A valid replacement also invalidates the old descriptor until re-prepared.
        conn = 1;
        wide = 0;
        len  = 1;
        info = (1 << 9) | 20'h06a;
        flip = 0;
        @(negedge clk);
        lb = 1;
        #1;
        if (prepared || fr) $fatal(1, "valid replacement did not mask");
        @(negedge clk);
        lb = 0;
        sv = 1;
        byte_data = payload(0, 1);
        @(negedge clk);
        sv = 0;
        while (!loaded) @(negedge clk);
        if (prepared || fr) $fatal(1, "valid replacement exposed stale wave");
        prep = 1;
        @(negedge clk);
        prep = 0;
        while (!prepared) @(negedge clk);
        fire = 1;
        @(negedge clk);
        fire = 0;
        while (!valid) @(negedge clk);
        ready  = 0;
        cancel = 1;
        #1;
        if (valid || prepared || fr) $fatal(1, "busy cancel did not mask");
        @(negedge clk);
        cancel = 0;
        ready  = 1;
        #1;
        if (prepared || fr || busy) $fatal(1, "busy cancel retained");
        load_and_prepare(0);
        // Invalid replacement must retire the old object immediately.
        @(negedge clk);
        len  = 1;
        info = 4;
        lb   = 1;
        #1;
        if (prepared || fr) $fatal(1, "replacement did not mask");
        @(negedge clk);
        lb = 0;
        if (prepared || fr || !reject) $fatal(1, "invalid replacement retained");
        conn = 0;
        wide = 0;
        len  = 1;
        info = (1 << 12) | 3;
        flip = 0;
        load_and_prepare(0);
        flip = 1;
        #1;
        if (fr) $fatal(1, "A1 flip admitted");
        fire = 1;
        @(negedge clk);
        fire = 0;
        flip = 0;
        #1;
        if (!prepared || !fr) $fatal(1, "A1 rejected flip lost preparation");
        cancel = 1;
        #1;
        if (prepared || fr || valid) $fatal(1, "cancel did not mask");
        @(negedge clk);
        cancel = 0;
        #1;
        if (prepared || fr) $fatal(1, "cancel retained");
        load_and_prepare(0);
        rst = 1;
        #1;
        if (prepared || fr || valid) $fatal(1, "reset did not mask");
        @(negedge clk);
        rst = 0;
        #1;
        if (prepared || fr) $fatal(1, "reset retained");
        $display("PASS retained_budget");
        $finish;
    end
endmodule

// Real type-1 framer -> one selected real lane -> pinned ADI FIFO -> actual CCM.
// Bit cadence emulates 1/2/4M input spacing, not a 2/4M RF demodulator.
