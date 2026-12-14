// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_frame_rx;
    parameter integer CONFIG_BOUNDS = 0;
    parameter integer PAYLOAD_READ_CLOCK = 0;
    parameter real SOURCE_HALF = 5;
    parameter real PROCESS_HALF = 2;
    reg rd_clk = 0, read_running = 1;
    reg payload_rd_en = 0, d_rd_en = 0;
    reg [1:0] payload_rd_phase = 0, d_rd_phase = 0;
    always #(PROCESS_HALF) if (read_running) rd_clk = !rd_clk;
    reg clk = 0, rst = 1, cancel = 0, cfg_load = 0;
    reg cfg_connect = 1, cfg_crc32 = 0;
    reg [23:0] cfg_lid = 0;
    reg [ 6:0] cfg_seed = 0;
    reg [31:0] cfg_crc_init = 0;
    wire cfg_busy, cfg_valid, cfg_reject;
    wire [2:0] cfg_error;
    wire [31:0] cfg_reject_count;
    reg s_valid = 0;
    wire s_ready;
    reg signed [15:0] s_i = 0, s_q = 0;
    reg [63:0] s_sample = 0;
    reg bit_valid = 0, bit_value = 0, bit_disc = 0;
    wire bit_ready;
    wire frame_valid, frame_connect, frame_crc32;
    reg frame_ready = 0;
    wire [10:0] frame_length;
    wire [19:0] frame_info;
    wire [63:0] frame_sample, frame_segment;
    wire [ 1:0] frame_phase;
    reg  [10:0] rd_addr = 0;
    wire [ 7:0] rd_data;
    wire [31:0] duplicates, crc12_fail_count, crc24_fail_count, crc32_fail_count;
    wire [31:0] unsupported_count, overflow_count, gap_count;
    // Verdict/tap outputs are covered by the tx_chain/reply benches.
    wire [3:0] ev_header_ok, ev_body_ok, ev_body_fail, ev_truncated;
    wire [79:0] ev_info;
    wire [255:0] ev_sync, ev_segment, ev_last;
    wire [127:0] ev_progress;
    wire [ 63:0] ev_terminal;
    wire [3:0] tap_payload, tap_crc, tap_plain, tap_byte_valid;
    wire [31:0] tap_byte_data;
    wire [43:0] tap_byte_index;
    sle_phy_rx_frame_chain #(
        .PAYLOAD_READ_CLOCK(PAYLOAD_READ_CLOCK)
    ) dut (
        .cfg_rate(2'd0),
        .cfg_factory(1'b0),
        .payload_hold(4'b0),
        .admission(1'b1),
        .groups_drained(),
        .transport_publish_valid(4'b0),
        .transport_publish_allow(24'b0),
        .agg_hdr_valid(),
        .agg_hdr_lanes(),
        .agg_hdr_agree_lanes(),
        .agg_hdr_within24_lanes(),
        .agg_hdr_sync32(),
        .agg_hdr_info(),
        .agg_body_valid(),
        .agg_body_ok_lanes(),
        .agg_body_fail_lanes(),
        .agg_body_trunc_lanes(),
        .agg_body_sync32(),
        .agg_body_info(),
        .agg_body_sync_low(),
        .agg_terminal_low(),
        .reply_publish_valid(4'b0),
        .reply_publish_allow(200'b0),
        .*
    );

    wire d_cfg_busy, d_cfg_valid, d_cfg_reject;
    wire [ 2:0] d_cfg_error;
    wire [31:0] d_cfg_reject_count;
    wire d_valid, d_connect, d_crc32;
    reg d_ready = 0;
    wire [10:0] d_length;
    wire [19:0] d_info;
    wire [63:0] d_sample, d_segment;
    wire [ 1:0] d_phase;
    reg  [10:0] d_addr = 0;
    wire [ 7:0] d_data;
    wire [31:0] d_fail12, d_fail24, d_fail32, d_unsupported, d_overflow, d_gap;
    sle_phy_frame_rx #(
        .PAYLOAD_READ_CLOCK(PAYLOAD_READ_CLOCK)
    ) direct (
        .rd_clk(rd_clk),
        .payload_rd_en(d_rd_en),
        .payload_rd_phase(d_rd_phase),
        .admission(1'b1),
        .clk(clk),
        .rst(rst),
        .cancel(cancel),
        .cfg_load(cfg_load),
        .cfg_connect(cfg_connect),
        .cfg_lid(cfg_lid),
        .cfg_seed(cfg_seed),
        .cfg_crc32(cfg_crc32),
        .cfg_crc_init(cfg_crc_init),
        .cfg_busy(d_cfg_busy),
        .cfg_valid(d_cfg_valid),
        .cfg_reject(d_cfg_reject),
        .cfg_error(d_cfg_error),
        .cfg_reject_count(d_cfg_reject_count),
        .s_valid(bit_valid),
        .s_ready(bit_ready),
        .s_bit(bit_value),
        .s_discontinuity(bit_disc),
        .s_sample(s_sample),
        .frame_valid(d_valid),
        .frame_ready(d_ready),
        .frame_connect(d_connect),
        .frame_crc32(d_crc32),
        .frame_length(d_length),
        .frame_info(d_info),
        .frame_sample(d_sample),
        .frame_segment(d_segment),
        .frame_phase(d_phase),
        .rd_addr(d_addr),
        .rd_data(d_data),
        .crc12_fail_count(d_fail12),
        .crc24_fail_count(d_fail24),
        .crc32_fail_count(d_fail32),
        .unsupported_count(d_unsupported),
        .overflow_count(d_overflow),
        .gap_count(d_gap)
    );
    integer mode[0:8], wide[0:8], lengths[0:8], seeds[0:8], sizes[0:8];
    reg [23:0] lids[0:8];
    reg [31:0] inits[0:8], syncs[0:8];
    reg [19:0] infos[0:8];
    reg bits[0:8][0:16471];
    integer cycle = 0, frames = 0, candidates = 0, quadrant = 0, selected = 0;
    reg [63:0] tag = 1026, base;
    reg first_bit = 0;
    integer fd, rc, n, k, j, id, empty, value, waited;
    integer old24, old32, old12, olduns, oldreject;
    string path;

    task tick;
        begin
            #(SOURCE_HALF);
            if ((rst || cancel || cfg_load) && (s_ready || bit_ready || frame_valid || d_valid))
                $fatal(1, "control handshake masking");
            if (cfg_busy && (s_ready || bit_ready || frame_valid || d_valid))
                $fatal(1, "data exposed during context construction");
            clk = 1;
            #1;
            if (cfg_busy !== d_cfg_busy || cfg_valid !== d_cfg_valid || cfg_error !== d_cfg_error)
                $fatal(1, "context engine divergence");
            #(SOURCE_HALF - 1);
            clk   = 0;
            cycle = cycle + 1;
        end
    endtask
    task idle(input integer count);
        begin
            s_valid   = 0;
            bit_valid = 0;
            bit_disc  = 0;
            repeat (count) tick();
        end
    endtask
    task configure(input integer which);
        begin
            selected = which;
            s_valid = 0;
            bit_valid = 0;
            bit_disc = 0;
            frame_ready = 0;
            d_ready = 0;
            cfg_connect = mode[which];
            cfg_crc32 = wide[which];
            cfg_lid = lids[which];
            cfg_seed = seeds[which];
            cfg_crc_init = inits[which];
            cfg_load = 1;
            tick();
            cfg_load = 0;
            // Runtime input pins can change after capture without reconfiguring.
            cfg_connect = ~cfg_connect;
            cfg_crc32 = ~cfg_crc32;
            cfg_lid = ~cfg_lid;
            cfg_seed = ~cfg_seed;
            cfg_crc_init = ~cfg_crc_init;
            #1;
            waited = 0;
            while (cfg_busy && waited < 65) begin
                tick();
                waited = waited + 1;
            end
            if (!cfg_valid || !s_ready || cfg_error || cfg_reject ||
                waited !== (mode[which] ? 59 : 0))
                $fatal(
                    1,
                    "configuration failure case=%0d waited=%0d error=%0d",
                    which,
                    waited,
                    cfg_error
                );
            if (direct.sync_word !== syncs[which] || dut.decoder.sync_word !== syncs[which])
                $fatal(1, "PL BCH disagrees with C/GF2");
            if (d_valid || frame_valid) $fatal(1, "stale context frame survived");
        end
    endtask
    task reject_config(input reg conn, input reg [23:0] lid, input reg crc32, input reg [31:0] init,
                       input integer error);
        begin
            s_valid = 0;
            bit_valid = 0;
            cfg_connect = conn;
            cfg_lid = lid;
            cfg_crc32 = crc32;
            cfg_crc_init = init;
            cfg_seed = 77;
            oldreject = cfg_reject_count;
            cfg_load = 1;
            tick();
            cfg_load = 0;
            #1;
            waited = 0;
            while (cfg_busy && waited < 65) begin
                tick();
                waited = waited + 1;
            end
            if (cfg_valid || s_ready || cfg_error !== error || !cfg_reject)
                $fatal(1, "invalid context not rejected error=%0d", cfg_error);
            tick();  // rejection counter commits on the cycle after its pulse
            if (cfg_reject_count !== oldreject + 1 || d_cfg_reject_count !== cfg_reject_count)
                $fatal(1, "reject count");
        end
    endtask
    task prime;
        begin
            // IQ-only priming sample; the next 4 samples reproduce one bit.
            // This is exact synthetic discriminator excitation, not GFSK/RF.
            quadrant = 0;
            s_i = 1000;
            s_q = 0;
            s_sample = tag - 1;
            s_valid = 1;
            bit_valid = 0;
            bit_disc = 0;
            tick();
            s_valid   = 0;
            first_bit = 1;
        end
    endtask
    task send_bit(input reg b);
        begin
            quadrant = (quadrant + (b ? 1 : 3)) % 4;
            case (quadrant)
                0: begin
                    s_i = 1000;
                    s_q = 0;
                end
                1: begin
                    s_i = 0;
                    s_q = 1000;
                end
                2: begin
                    s_i = -1000;
                    s_q = 0;
                end
                3: begin
                    s_i = 0;
                    s_q = -1000;
                end
            endcase
            s_valid   = 1;
            bit_valid = 1;
            bit_value = b;
            bit_disc  = first_bit;
            s_sample  = tag;
            #1;
            if (!s_ready || !bit_ready) $fatal(1, "unexpected RX backpressure");
            tick();
            tag = tag + 1;
            first_bit = 0;
        end
    endtask
    task stream(input integer which, input integer first, input integer last, input integer flip);
        reg b;
        begin
            for (integer bi = first; bi < last; bi = bi + 1) begin
                b = bits[which][bi] ^ (bi == flip);
                repeat (4) send_bit(b);
            end
            idle(10);
        end
    endtask
    task no_frame;
        begin
            idle(20);
            if (frame_valid || d_valid) $fatal(1, "bad/partial frame published");
        end
    endtask
    task drain(input integer which, input reg [63:0] first_sample, input reg [63:0] seg,
               input integer first_phase);
        reg [63:0] expected_sample;
        reg [ 7:0] expected_byte;
        begin
            // Direct decoder exposes every sealed phase; the IQ chain must
            // publish exactly the earliest one and suppress the other three.
            for (integer ph = first_phase; ph < 4; ph = ph + 1) begin
                waited = 0;
                while (!d_valid && waited < 12) begin
                    idle(1);
                    waited = waited + 1;
                end
                expected_sample = first_sample + ph;
                if (!d_valid || d_length !== lengths[which] || d_info !== infos[which] ||
                    d_connect !== mode[which] || d_crc32 !== wide[which] || d_sample !==
                    expected_sample || d_segment !== seg || d_phase !== expected_sample[1:0])
                    $fatal(
                        1,
                        "candidate metadata case=%0d phase=%0d gotlen=%0d sample=%0d seg=%0d",
                        which,
                        ph,
                        d_length,
                        d_sample,
                        d_segment
                    );
                d_rd_phase = d_phase;
                d_rd_en = 1;
                for (integer a = 0; a < lengths[which]; a = a + 1) begin
                    d_addr = a;
                    tick();
                    expected_byte = a * 29 + which * 17 + lengths[which];
                    if (d_data !== expected_byte || !d_valid || d_sample !== expected_sample)
                        $fatal(
                            1,
                            "candidate RAM ownership case=%0d phase=%0d addr=%0d got=%h expected=%h"
                                ,
                            which,
                            ph,
                            a,
                            d_data,
                            expected_byte
                        );
                end
                d_rd_en = 0;
                d_addr  = lengths[which] - 1;
                d_ready = 1;
                tick();
                d_ready = 0;
                if (d_data !== expected_byte) $fatal(1, "consume-edge synchronous read");
                candidates = candidates + 1;
            end
            if (!frame_valid || frame_length !== lengths[which] || frame_info !== infos[which] ||
                frame_sample !== first_sample + first_phase || frame_segment !== seg || frame_phase !==
                ((first_sample + first_phase) & 3) || frame_connect !== mode[which] || frame_crc32 !== wide[which])
                $fatal(
                    1,
                    "IQ chain metadata case=%0d sample=%0d expected=%0d seg=%0d",
                    which,
                    frame_sample,
                    first_sample,
                    frame_segment
                );
            payload_rd_phase = frame_phase;
            payload_rd_en = 1;
            for (integer a = 0; a < lengths[which]; a = a + 1) begin
                rd_addr = a;
                tick();
                expected_byte = a * 29 + which * 17 + lengths[which];
                if (rd_data !== expected_byte || !frame_valid || frame_sample !== first_sample + first_phase)
                    $fatal(1, "chain payload case=%0d addr=%0d", which, a);
            end
            payload_rd_en = 0;
            if (PAYLOAD_READ_CLOCK) begin
                // Disabled reads cannot switch to a different lane or address.
                payload_rd_phase = frame_phase ^ 2'b11;
                rd_addr = 0;
                idle(3);
                if (rd_data !== expected_byte) $fatal(1, "disabled read changed payload");
                @(negedge rd_clk);
                read_running = 0;
                payload_rd_en = 1;
                payload_rd_phase = frame_phase;
                idle(5);
                if (!frame_valid || rd_data !== expected_byte)
                    $fatal(1, "stopped read clock lost sealed frame/data");
                read_running = 1;
                tick();
                if (rd_data !== ((which * 17 + lengths[which]) & 255))
                    $fatal(1, "resumed read clock returned wrong byte");
                rd_addr = lengths[which] - 1;
                tick();
                payload_rd_en = 0;
            end
            rd_addr = lengths[which] - 1;
            frame_ready = 1;
            tick();
            frame_ready = 0;
            if (rd_data !== expected_byte) $fatal(1, "chain consume read");
            frames = frames + 1;
            no_frame();
            if (duplicates !== 3 - first_phase) $fatal(1, "dedup count got=%0d", duplicates);
        end
    endtask

    // Empty A2 is sync+header+CRC12 and seals with no payload or body CRC
    // (D-A2-CRC, inferred); same four-candidate and dedup contract as drain.
    task drain_empty(input integer which, input reg [63:0] first_sample);
        reg [63:0] expected_sample;
        begin
            for (integer ph = 0; ph < 4; ph = ph + 1) begin
                waited = 0;
                while (!d_valid && waited < 12) begin
                    idle(1);
                    waited = waited + 1;
                end
                expected_sample = first_sample + ph;
                if (!d_valid || d_length !== 0 || d_info !== infos[which] || !d_connect ||
                    d_crc32 !== wide[which] || d_sample !== expected_sample || d_segment !== 1)
                    $fatal(
                        1,
                        "empty candidate metadata phase=%0d len=%0d sample=%0d",
                        ph,
                        d_length,
                        d_sample
                    );
                d_ready = 1;
                tick();
                d_ready = 0;
                candidates = candidates + 1;
            end
            if (!frame_valid || frame_length !== 0 || frame_info !== infos[which] ||
                frame_sample !== first_sample || frame_segment !== 1 || !frame_connect)
                $fatal(
                    1, "empty IQ chain metadata sample=%0d expected=%0d", frame_sample, first_sample
                );
            frame_ready = 1;
            tick();
            frame_ready = 0;
            frames = frames + 1;
            no_frame();
            if (duplicates !== 3) $fatal(1, "empty dedup count got=%0d", duplicates);
        end
    endtask

    task config_bounds;
        integer count, conn, wide_crc, seed_value, error, rejected;
        reg [23:0] lid;
        reg [31:0] initial_crc, expected_sync;
        begin
            if (!$value$plusargs("BOUNDS=%s", path)) $fatal(1, "missing config bounds");
            fd = $fopen(path, "r");
            if (!fd) $fatal(1, "cannot open config bounds");
            rc = $fscanf(fd, "%d", count);
            if (rc != 1 || count <= 0) $fatal(1, "config bounds count");
            rejected = 0;
            for (integer row = 0; row < count; row++) begin
                rc = $fscanf(
                    fd,
                    "%d %d %h %d %h %d %h",
                    conn,
                    wide_crc,
                    lid,
                    seed_value,
                    initial_crc,
                    error,
                    expected_sync
                );
                if (rc != 7 || seed_value < 0 || seed_value > 127) $fatal(1, "config bounds row");
                cfg_connect = conn;
                cfg_crc32 = wide_crc;
                cfg_lid = lid;
                cfg_seed = seed_value;
                cfg_crc_init = initial_crc;
                cfg_load = 1;
                tick();
                cfg_load = 0;
                #1;
                waited = 0;
                while (cfg_busy && waited < 65) begin
                    tick();
                    waited++;
                end
                if (cfg_busy || cfg_error !== error || cfg_valid !== (error == 0) ||
                    s_ready !== (error == 0) || cfg_reject !== (error != 0))
                    $fatal(
                        1,
                        "config bound row=%0d lid=%h seed=%0d error=%0d want=%0d",
                        row,
                        lid,
                        seed_value,
                        cfg_error,
                        error
                    );
                if (error == 0 && (dut.decoder.sync_word !== expected_sync ||
                                  dut.decoder.seed !== seed_value[6:0]))
                    $fatal(1, "independent BCH/seed row=%0d", row);
                if (frame_valid || d_valid) $fatal(1, "configuration published a stale frame");
                rejected += error != 0;
                tick();
                if (cfg_reject_count != rejected || d_cfg_reject_count != rejected)
                    $fatal(1, "config boundary rejection count");
                $display("CONFIG_BOUND row=%0d lid=%06h seed=%0d connect=%0d crc32=%0d error=%0d",
                         row, lid, seed_value, conn, wide_crc, error);
            end
            $fclose(fd);
            $display("PASS config_bounds cases=%0d rejected=%0d", count, rejected);
        end
    endtask

    initial begin
        if (CONFIG_BOUNDS) begin
            tick();
            rst = 0;
            idle(2);
            config_bounds();
            $finish;
        end
        if (!$value$plusargs("VECTORS=%s", path)) $fatal(1, "missing vectors");
        fd = $fopen(path, "r");
        if (!fd) $fatal(1, "cannot open vectors");
        rc = $fscanf(fd, "%d", n);
        if (rc != 1 || n != 9) $fatal(1, "case count");
        for (k = 0; k < 9; k = k + 1) begin
            rc = $fscanf(
                fd,
                "%d %d %d %d %d %h %d %h %h %d %h",
                id,
                mode[k],
                wide[k],
                lengths[k],
                empty,
                lids[k],
                seeds[k],
                inits[k],
                infos[k],
                sizes[k],
                syncs[k]
            );
            if (rc != 11 || id != k || sizes[k] > 16472) $fatal(1, "vector header");
            for (j = 0; j < sizes[k]; j = j + 1) begin
                rc = $fscanf(fd, "%d", value);
                if (rc != 1 || value < 0 || value > 1) $fatal(1, "vector bit");
                bits[k][j] = value;
            end
        end
        $fclose(fd);
        tick();
        rst = 0;
        idle(2);
        reject_config(0, 24'hffffff, 1, 32'h00555555, 1);
        reject_config(1, 24'hffffff, 0, 32'h00555555, 2);
        reject_config(1, 24'h750967, 0, 32'h00555555, 3);
        for (k = 0; k < 6; k = k + 1) begin
            configure(k);
            prime();
            base = tag;
            stream(k, 0, sizes[k], -1);
            drain(k, base, 1, 0);
        end
        configure(1);
        prime();
        old24 = crc24_fail_count;
        stream(1, 0, sizes[1], sizes[1] - 1);
        no_frame();
        if (crc24_fail_count !== old24 + 4 || d_fail24 !== crc24_fail_count)
            $fatal(1, "CRC24 rejection");
        // First header phase fails its body CRC; the other complete phases
        // must remain eligible. Corrupt only that phase's final CRC bit.
        configure(1);
        prime();
        base  = tag;
        old24 = crc24_fail_count;
        for (integer bi = 0; bi < sizes[1]; bi++)
        for (integer ph = 0; ph < 4; ph++) send_bit(bits[1][bi] ^ (bi == sizes[1] - 1 && ph == 0));
        idle(10);
        if (crc24_fail_count !== old24 + 1 || d_fail24 !== crc24_fail_count)
            $fatal(1, "single first-phase CRC failure");
        drain(1, base, 1, 1);
        $display("PASS first_phase_crc_failure later_phases=3 delivered=1 duplicates=2");
        configure(4);
        prime();
        old32 = crc32_fail_count;
        stream(4, 0, sizes[4], sizes[4] - 1);
        no_frame();
        if (crc32_fail_count !== old32 + 4 || d_fail32 !== crc32_fail_count)
            $fatal(1, "CRC32 rejection");
        configure(4);
        prime();
        old12 = crc12_fail_count;
        stream(4, 0, 64, 52);
        no_frame();
        if (crc12_fail_count !== old12 + 4 || d_fail12 !== crc12_fail_count)
            $fatal(1, "CRC12 rejection");
        // Empty A2 = first 64 bits of vector 6 (its CRC24 tail is not sent).
        configure(6);
        prime();
        base = tag;
        stream(6, 0, 64, -1);
        drain_empty(6, base);
        configure(6);
        prime();
        old12 = crc12_fail_count;
        stream(6, 0, 64, 52);
        no_frame();
        if (crc12_fail_count !== old12 + 4 || d_fail12 !== crc12_fail_count)
            $fatal(1, "empty CRC12 rejection");
        // Nonempty zero length stays unsupported.
        configure(7);
        prime();
        olduns = unsupported_count;
        stream(7, 0, 64, -1);
        no_frame();
        if (unsupported_count !== olduns + 4 || d_unsupported !== unsupported_count)
            $fatal(1, "unsupported zero length");
        // Context load discards partial state, then a different LID/CRC works.
        configure(2);
        prime();
        stream(2, 0, 100, -1);
        configure(4);
        tag = 2002;
        prime();
        base = tag;
        stream(4, 0, sizes[4], -1);
        drain(4, base, 1, 0);
        // Reconfiguration also invalidates a sealed, stalled descriptor/read.
        configure(0);
        prime();
        stream(0, 0, sizes[0], -1);
        configure(3);
        tag = 4002;
        prime();
        base = tag;
        stream(3, 0, sizes[3], -1);
        drain(3, base, 1, 0);
        // Backward sample reset clears partial candidates and marks a new segment.
        configure(4);
        tag = 10002;
        prime();
        stream(4, 0, 100, -1);
        tag = 2002;
        prime();
        base = tag;
        stream(4, 0, sizes[4], -1);
        drain(4, base, 2, 0);
        // A later discontinuity preserves already sealed frames and their generation.
        configure(0);
        tag = 5002;
        prime();
        base = tag;
        stream(0, 0, sizes[0], -1);
        tag = 1002;
        prime();
        send_bit(0);
        idle(10);
        drain(0, base, 1, 0);
        configure(4);
        prime();
        stream(4, 0, 100, -1);
        cancel = 1;
        tick();
        cancel = 0;
        idle(5);
        if (cfg_valid || s_ready || frame_valid || d_valid) $fatal(1, "cancel did not disable");
        // One new runtime A1 mode smoke check, not a repeat A1 primitive sweep.
        configure(8);
        prime();
        base = tag;
        stream(8, 0, sizes[8], -1);
        drain(8, base, 1, 0);
        if (frames != 13 || candidates != 51 || cfg_reject_count != 3 || unsupported_count != 4)
            $fatal(1, "coverage summary");
        $display(
            "PASS frame_rx cycles=%0d transactions=%0d candidates=%0d CRC12=%0d CRC24=%0d CRC32=%0d unsupported=%0d cfg-reject=%0d",
            cycle, frames, candidates, crc12_fail_count, crc24_fail_count, crc32_fail_count,
            unsupported_count, cfg_reject_count);
        $finish;
    end
    initial begin
        #(2000000 * SOURCE_HALF);
        $fatal(1, "timeout");
    end
endmodule
