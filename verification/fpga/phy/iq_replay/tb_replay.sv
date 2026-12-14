// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_replay;
    parameter integer IQ_SMOOTH = 1;
    reg [1:0] rate = 0;
    wire [63:0] sync_span = rate == 1 ? 248 : rate == 3 ? 496 : 124;
    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1, cfg = 0, valid = 0;
    reg signed [15:0] i = 0, q = 0;
    reg [63:0] sample = 0, first_sample;
    integer lid, seed, init24, connect_mode, nsamples, fd, ef, bf, df, ff, lf, rc, n, ii, qq;
    integer cycles = 0, decisions = 0, frames = 0, test_gap = -1;
    string iq_path, outdir;
    wire ready, cfg_busy, cfg_valid, cfg_reject, frame_valid, frame_connect, frame_crc32;
    wire [2:0] cfg_error;
    wire [31:0] cfg_reject_count, duplicates, crc12_fail, crc24_fail, crc32_fail, unsupported,
        overflow, gap;
    wire [10:0] frame_length;
    wire [19:0] frame_info;
    wire [63:0] frame_sample, frame_segment, terminal;
    wire [1:0] frame_phase;
    wire [7:0] rd_data;
    wire [3:0] eh, eb, efail, et, tp, tc, plain;
    wire [79:0] info;
    wire [255:0] sync_tag, segments, last_tag;
    wire [127:0] progress;
    reg held = 0;
    reg [162:0] held_metadata;
    sle_phy_rx_frame_chain #(
        .MULTIRATE(1),
        .IQ_SMOOTH(IQ_SMOOTH)
    ) dut (
        .clk(clk),
        .rst(rst),
        .cancel(1'b0),
        .cfg_load(cfg),
        .cfg_rate(rate),
        .cfg_factory(1'b0),
        .cfg_seed(seed[6:0]),
        .cfg_connect(connect_mode[0]),
        .cfg_lid(lid[23:0]),
        .cfg_crc32(1'b0),
        .cfg_crc_init(init24),
        .cfg_busy(cfg_busy),
        .cfg_valid(cfg_valid),
        .cfg_reject(cfg_reject),
        .cfg_error(cfg_error),
        .cfg_reject_count(cfg_reject_count),
        .s_valid(valid),
        .s_ready(ready),
        .s_i(i),
        .s_q(q),
        .s_sample(sample),
        .frame_valid(frame_valid),
        .frame_ready(1'b0),
        .frame_connect(frame_connect),
        .frame_crc32(frame_crc32),
        .frame_length(frame_length),
        .frame_info(frame_info),
        .frame_sample(frame_sample),
        .frame_segment(frame_segment),
        .frame_phase(frame_phase),
        .rd_addr(11'd0),
        .rd_data(rd_data),
        .duplicates(duplicates),
        .crc12_fail_count(crc12_fail),
        .crc24_fail_count(crc24_fail),
        .crc32_fail_count(crc32_fail),
        .unsupported_count(unsupported),
        .overflow_count(overflow),
        .gap_count(gap),
        .ev_header_ok(eh),
        .ev_body_ok(eb),
        .ev_body_fail(efail),
        .ev_truncated(et),
        .ev_info(info),
        .ev_sync(sync_tag),
        .ev_segment(segments),
        .ev_last(last_tag),
        .ev_progress(progress),
        .ev_terminal(terminal),
        .tap_payload(tp),
        .tap_crc(tc),
        .tap_plain(plain)
    );

    always @(posedge clk) begin
        cycles = cycles + 1;
        if (cycles > 200000) $fatal(1, "replay watchdog");
        if (!rst && cfg_reject) $fatal(1, "configuration rejected code=%0d", cfg_error);
        if (!rst && dut.bit_valid && dut.bit_ready) begin
            if ((^dut.bit_value === 1'bx) || (^dut.bit_sample === 1'bx))
                $fatal(1, "unknown decision");
            $fdisplay(df, "%0d,%0d,%0d", dut.bit_sample, dut.bit_value, dut.bit_discontinuity);
            decisions = decisions + 1;
        end
        if (!rst && frame_valid) begin
            if (!held) begin
                held = 1;
                frames = frames + 1;
                held_metadata = {
                    frame_length,
                    frame_info,
                    frame_sample,
                    frame_segment,
                    frame_phase,
                    frame_connect,
                    frame_crc32
                };
                $fdisplay(
                    ff,
                    "{\"lane\":%0d,\"segment\":%0d,\"sync\":%0d,\"rawinfo\":%0d,\"length\":%0d,\"connect\":%0d,\"crc32\":%0d,\"consumed\":false}",
                    frame_phase, frame_segment, frame_sample, frame_info, frame_length,
                    frame_connect, frame_crc32);
            end
            else if (held_metadata !== {frame_length, frame_info, frame_sample, frame_segment,
                                        frame_phase, frame_connect, frame_crc32})
                $fatal(1, "unconsumed frame changed");
        end
        if (!rst && held && !frame_valid) $fatal(1, "unconsumed frame disappeared");
    end

    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : monitor
            task event_row(input string kind, input [63:0] anchor, seg, input [19:0] raw);
                $fdisplay(
                    ef,
                    "{\"event\":\"%s\",\"lane\":%0d,\"segment\":%0d,\"sync\":%0d,\"terminal\":%0d,\"last\":%0d,\"progress\":%0d,\"rawinfo\":%0d,\"state\":%0d,\"full\":%0d}",
                    kind, g, seg, anchor, terminal, last_tag[g*64+:64], progress[g*32+:32], raw,
                    dut.decoder.lanes[g].lane.state, dut.decoder.lanes[g].lane.full);
            endtask
            task tap_row(input string kind);
                $fdisplay(
                    bf, "%0d,%0d,%0d,%0d,%s,%0d,%0d,%0d,%0d,%0d", g, segments[g*64+:64],
                    sync_tag[g*64+:64], dut.bit_sample, kind,
                    tp[g] ? 8 * dut.decoder.lanes[g].lane.byte_index + dut.decoder.lanes[g].lane.bit_count : dut.decoder.lanes[g].lane.bit_count,
                    plain[g], dut.bit_value, progress[g*32+:32], info[g*20+:20]);
            endtask
            // Acceptance-edge probes run before the parser's nonblocking updates.
            always @(posedge clk)
                if (!rst) begin
                    if (dut.decoder.lanes[g].lane.accept && !dut.decoder.lanes[g].lane.full &&
                        dut.decoder.lanes[g].lane.state == 0 && dut.decoder.lanes[g].lane.sync_hit)
                        event_row("sync", dut.decoder.native_sample - sync_span,
                                  dut.decoder.segment, 20'd0);
                    if (dut.decoder.lanes[g].lane.crc12_fail)
                        event_row("header_fail", sync_tag[g*64+:64], segments[g*64+:64],
                                  info[g*20+:20]);
                    if (eh[g])
                        event_row("header_ok", sync_tag[g*64+:64], segments[g*64+:64],
                                  info[g*20+:20]);
                    if (eb[g])
                        event_row("body_ok", sync_tag[g*64+:64], segments[g*64+:64],
                                  info[g*20+:20]);
                    if (efail[g])
                        event_row("body_fail", sync_tag[g*64+:64], segments[g*64+:64],
                                  info[g*20+:20]);
                    if (et[g])
                        event_row("truncated", sync_tag[g*64+:64], segments[g*64+:64],
                                  info[g*20+:20]);
                    if (dut.decoder.lanes[g].lane.overflow)
                        event_row("fullslot_sync", dut.decoder.native_sample - sync_span,
                                  dut.decoder.segment, 20'd0);
                    if (tp[g]) tap_row("payload");
                    else if (tc[g]) tap_row("crc");
                end
            task final_row;
                $fdisplay(
                    lf,
                    "{\"lane\":%0d,\"segment\":%0d,\"sync\":%0d,\"last\":%0d,\"progress\":%0d,\"rawinfo\":%0d,\"state\":%0d,\"full\":%0d}",
                    g, segments[g*64+:64], sync_tag[g*64+:64], last_tag[g*64+:64],
                    progress[g*32+:32], info[g*20+:20], dut.decoder.lanes[g].lane.state,
                    dut.decoder.lanes[g].lane.full);
            endtask
        end
    endgenerate
    initial begin
        if (!$value$plusargs(
                "IQ=%s", iq_path
            ) || !$value$plusargs(
                "OUT=%s", outdir
            ) || !$value$plusargs(
                "FIRST=%h", first_sample
            ) || !$value$plusargs(
                "COUNT=%d", nsamples
            ) || !$value$plusargs(
                "LID=%h", lid
            ) || !$value$plusargs(
                "SEED=%h", seed
            ) || !$value$plusargs(
                "INIT=%h", init24
            ) || !$value$plusargs(
                "CONNECT=%d", connect_mode
            ))
            $fatal(1, "missing replay configuration");
        rc = $value$plusargs("RATE=%d", rate);
        rc = $value$plusargs("TEST_GAP_AT=%d", test_gap);
        fd = $fopen(iq_path, "r");
        ef = $fopen({outdir, "/events.jsonl"}, "w");
        bf = $fopen({outdir, "/taps.csv"}, "w");
        df = $fopen({outdir, "/decisions.csv"}, "w");
        ff = $fopen({outdir, "/frames.jsonl"}, "w");
        lf = $fopen({outdir, "/lanes_final.jsonl"}, "w");
        if (!fd || !ef || !bf || !df || !ff || !lf) $fatal(1, "open failed");
        $fdisplay(bf, "lane,segment,sync,sample,kind,bit_index,plain,raw_bit,progress,rawinfo");
        $fdisplay(df, "sample,raw_bit,discontinuity");
        repeat (3) @(negedge clk);
        rst = 0;
        @(negedge clk);
        cfg = 1;
        @(negedge clk);
        cfg = 0;
        wait (cfg_valid);
        @(negedge clk);
        for (n = 0; n < nsamples; n = n + 1) begin
            rc = $fscanf(fd, "%d %d", ii, qq);
            if (rc != 2 || ii < -32768 || ii > 32767 || qq < -32768 || qq > 32767)
                $fatal(1, "invalid IQ input");
            i = ii;
            q = qq;
            sample = first_sample + n;
            if (test_gap >= 0 && n >= test_gap) sample = sample + 64'd2;
            valid = 1;
            @(posedge clk);
            if (!ready) $fatal(1, "unexpected PHY input backpressure");
            @(negedge clk);
            valid = 0;
            // Match capture source's two-clock sample cadence, without fake IQ.
            @(negedge clk);
        end
        rc = $fscanf(fd, "%d %d", ii, qq);
        if (rc == 2) $fatal(1, "extra IQ data");
        $fclose(fd);
        // Drain pipeline only: do not invent extra sample tags or force a gap.
        repeat (32) @(negedge clk);
        if (test_gap < 0 && decisions != (rate == 3 ? nsamples / 4 : nsamples) - (IQ_SMOOTH ? 3 : 1))
            $fatal(1, "decision count");
        monitor[0].final_row();
        monitor[1].final_row();
        monitor[2].final_row();
        monitor[3].final_row();
        $fclose(ef);
        $fclose(bf);
        $fclose(df);
        $fclose(ff);
        $fclose(lf);
        $display(
            "{\"event\":\"replay_done\",\"samples\":%0d,\"decisions\":%0d,\"frames_held\":%0d,\"crc12\":%0d,\"crc24\":%0d,\"crc32\":%0d,\"gap\":%0d,\"overflow\":%0d,\"unsupported\":%0d,\"duplicates\":%0d,\"full_mask\":%0d}",
            nsamples, decisions, frames, crc12_fail, crc24_fail, crc32_fail, gap, overflow,
            unsupported, duplicates, dut.decoder.full);
        $finish;
    end
endmodule
