// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_dac_hold;
    reg clk = 0, up_clk = 0, resetn = 0;
    always #62.5 clk = ~clk;
    always #5 up_clk = ~up_clk;
    reg tick = 0, active = 0, profile_ok = 1, monitor = 0;
    integer sent = 0, seen = 0, bad_seen = 0, cycles = 0;
    wire take = active && tick;
    wire [15:0] pulse_i = take ? 16'h1200 + sent * 16 : 16'd0;
    wire [15:0] pulse_q = take ? 16'hd100 - sent * 16 : 16'd0;
    wire [15:0] held_i, held_q;
    sle_phy_dac_hold hold_word (
        .dac_clk(clk),
        .resetn(resetn),
        .active(active),
        .profile_ok(profile_ok),
        .take(take),
        .s_i(pulse_i),
        .s_q(pulse_q),
        .dac_i(held_i),
        .dac_q(held_q)
    );
    reg wreq = 0;
    reg [13:0] waddr = 0;
    reg [31:0] wdata = 0;
    wire [11:0] good_i, good_q, bad_i, bad_q, good_i_out, good_q_out, bad_i_out, bad_q_out;
    wire [3:0] enabled;
    // Defaults match the ant channel: DDS and IQ-correction hardware remain
    // present. Configure data selection through the real upstream register bus.
    axi_ad9361_tx_channel #(
        .Q_OR_I_N(0),
        .CHANNEL_ID(0)
    ) gi (
        .dac_clk(clk),
        .dac_rst(!resetn),
        .dac_valid(tick),
        .dma_data(held_i),
        .adc_data(12'd0),
        .dac_data(good_i),
        .dac_data_out(good_i_out),
        .dac_data_in(good_q_out),
        .dac_enable(enabled[0]),
        .dac_data_sync(1'b0),
        .dac_dds_format(1'b0),
        .up_rstn(resetn),
        .up_clk(up_clk),
        .up_wreq(wreq),
        .up_waddr(waddr),
        .up_wdata(wdata),
        .up_wack(),
        .up_rreq(1'b0),
        .up_raddr(14'd0),
        .up_rdata(),
        .up_rack()
    );
    axi_ad9361_tx_channel #(
        .Q_OR_I_N(1),
        .CHANNEL_ID(1)
    ) gq (
        .dac_clk(clk),
        .dac_rst(!resetn),
        .dac_valid(tick),
        .dma_data(held_q),
        .adc_data(12'd0),
        .dac_data(good_q),
        .dac_data_out(good_q_out),
        .dac_data_in(good_i_out),
        .dac_enable(enabled[1]),
        .dac_data_sync(1'b0),
        .dac_dds_format(1'b0),
        .up_rstn(resetn),
        .up_clk(up_clk),
        .up_wreq(wreq),
        .up_waddr(waddr),
        .up_wdata(wdata),
        .up_wack(),
        .up_rreq(1'b0),
        .up_raddr(14'd0),
        .up_rdata(),
        .up_rack()
    );
    axi_ad9361_tx_channel #(
        .Q_OR_I_N(0),
        .CHANNEL_ID(0)
    ) bi (
        .dac_clk(clk),
        .dac_rst(!resetn),
        .dac_valid(tick),
        .dma_data(pulse_i),
        .adc_data(12'd0),
        .dac_data(bad_i),
        .dac_data_out(bad_i_out),
        .dac_data_in(bad_q_out),
        .dac_enable(enabled[2]),
        .dac_data_sync(1'b0),
        .dac_dds_format(1'b0),
        .up_rstn(resetn),
        .up_clk(up_clk),
        .up_wreq(wreq),
        .up_waddr(waddr),
        .up_wdata(wdata),
        .up_wack(),
        .up_rreq(1'b0),
        .up_raddr(14'd0),
        .up_rdata(),
        .up_rack()
    );
    axi_ad9361_tx_channel #(
        .Q_OR_I_N(1),
        .CHANNEL_ID(1)
    ) bq (
        .dac_clk(clk),
        .dac_rst(!resetn),
        .dac_valid(tick),
        .dma_data(pulse_q),
        .adc_data(12'd0),
        .dac_data(bad_q),
        .dac_data_out(bad_q_out),
        .dac_data_in(bad_i_out),
        .dac_enable(enabled[3]),
        .dac_data_sync(1'b0),
        .dac_dds_format(1'b0),
        .up_rstn(resetn),
        .up_clk(up_clk),
        .up_wreq(wreq),
        .up_waddr(waddr),
        .up_wdata(wdata),
        .up_wack(),
        .up_rreq(1'b0),
        .up_raddr(14'd0),
        .up_rdata(),
        .up_rack()
    );
    always @(negedge clk) if (resetn) tick <= !tick;
    always @(posedge clk) begin
        cycles <= cycles + 1;
        if (take) begin
            sent <= sent + 1;
            if (sent == 31) active <= 0;
        end
    end
    // Observe actual post-IQcor channel output updates. No hierarchical force,
    // behavioral replacement or source-selection shortcut is used.
    always @(posedge clk)
        if (monitor && enabled == 4'hf && gi.dac_iqcor_valid_s === 1'b1) begin
            #1;
            if (good_i !== 12'd0 || good_q !== 12'd0) begin
                if (seen >= 32 || good_i !== 12'h120 + seen || good_q !== 12'hd10 - seen)
                    $fatal(1, "held sample mismatch n=%0d i=%h q=%h", seen, good_i, good_q);
                seen = seen + 1;
            end
            if (bad_i !== 12'd0 || bad_q !== 12'd0) bad_seen = bad_seen + 1;
        end
    task write_reg(input [13:0] addr, input [31:0] data);
        begin
            @(negedge up_clk);
            wreq = 1;
            waddr = addr;
            wdata = data;
            @(negedge up_clk);
            wreq = 0;
        end
    endtask
    initial begin
        repeat (8) @(negedge clk);
        resetn = 1;
        // CHANNEL_CNTRL_7 at word address COMMON_ID11 / channel0,1 / offset6.
        write_reg(14'h1106, 32'd2);
        write_reg(14'h1116, 32'd2);
        repeat (200) @(negedge clk);
        if (enabled !== 4'hf) $fatal(1, "actual register transfer did not enable DMA");
        if (good_i !== 0 || good_q !== 0 || bad_i !== 0 || bad_q !== 0)
            $fatal(1, "actual channel pipeline did not settle to idle zero");
        @(negedge clk);
        #1;
        monitor = 1;
        active = 1;
        wait (sent == 32);
        repeat (50) @(negedge clk);
        if (seen != 32 || bad_seen != 0)
            $fatal(1, "seam evidence seen=%0d bad=%0d", seen, bad_seen);
        if (held_i !== 0 || held_q !== 0 || good_i !== 0 || good_q !== 0)
            $fatal(1, "idle not drained");
        $display("PASS_DAC_HOLD samples=%0d direct_samples=%0d cycles=%0d", seen, bad_seen, cycles);
        $finish;
    end
    initial begin
        #1000000;
        $fatal(1, "timeout");
    end
endmodule
