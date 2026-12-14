// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps
module tb_discriminator #(
    parameter integer IQ_SMOOTH = 1
);
  reg clk = 0;
  always #5 clk = ~clk;
  reg rst = 1, cancel = 0, s_valid = 0, m_ready = 0;
  reg signed [15:0] s_i = 0, s_q = 0;
  reg [63:0] s_sample = 0;
  wire s_ready, m_valid, m_bit, primed, m_discontinuity;
  wire [63:0] m_sample;
  wire [31:0] discontinuities;
  sle_phy_fm_discriminator #(.IQ_SMOOTH(IQ_SMOOTH)) dut (.*);

  // Observe all registered history and pipeline state, without modelling its
  // transitions. A blocked decision must freeze even invalid-stage data.
  wire [1023:0] pipeline_state = {
    dut.prev_i,
    dut.prev_q,
    dut.prev_sample,
    dut.segment_first,
    dut.raw_i1,
    dut.raw_q1,
    dut.raw_i2,
    dut.raw_q2,
    dut.history_count,
    dut.product_valid,
    dut.sum_valid,
    dut.decision_valid,
    dut.arithmetic.p1_reg_out1,
    dut.arithmetic.p2_reg_out1,
    dut.arithmetic.p3_reg_out1,
    dut.arithmetic.radio_reg_out1,
    dut.arithmetic.im_reg_out1,
    dut.arithmetic.re_reg_out1,
    dut.product_sample,
    dut.sum_sample,
    dut.product_first,
    dut.sum_first,
    dut.arithmetic.metric_reg_out1,
    m_bit,
    m_sample,
    m_discontinuity,
    primed,
    discontinuities
  };
  reg [1023:0] before_state;
  reg blocked;

  reg bits[0:8191], boundaries[0:8191];
  reg [63:0] tags[0:8191];
  reg signed [63:0] ims[0:8191], res[0:8191];
  integer born[0:8191];
  integer rd = 0, wr = 0, cycle = 0, accepted = 0, emitted = 0;
  integer stalls = 0, flushed = 0, cancel_held = 0, reset_held = 0;
  integer exact_latency = 0, gap_accepts = 0, marked = 0;
  integer advances = 0, frozen = 0, adjacent_boundaries = 0;
  reg last_output = 0;
  reg [63:0] last_output_tag = 0;
  integer op, ii, qq, produce, expected_bit, expected_first, count;
  reg [63:0] tag, expected_tag;
  reg signed [63:0] im, re;
  reg held = 0, held_bit, held_first, ref_primed = 0;
  reg [63:0] held_tag;
  reg [31:0] ref_count = 0;
  reg take;
  integer fd, rc, idx, control_op;
  reg [4095:0] path;

  task tick;
    begin
      @(negedge clk);
      rst = op == 3;
      cancel = op == 2;
      s_valid = op == 0 || op == 2 || op == 3;  // valid on flush tests priority
      s_i = ii;
      s_q = qq;
      s_sample = tag;
      m_ready = op != 6 && (cycle < 120 || (cycle % 23) < 11);
      @(posedge clk);
      take = s_valid && s_ready;
      blocked = !rst && !cancel && m_valid && !m_ready;
      before_state = pipeline_state;
      if (rst || cancel) begin
        if (s_ready !== 0 || m_valid !== 0)
          $fatal(1, "control did not mask handshakes cycle=%0d", cycle);
        if (held && cancel) cancel_held = cancel_held + 1;
        if (held && rst) reset_held = reset_held + 1;
        flushed = flushed + wr - rd;
        rd = 0;
        wr = 0;
        ref_primed = 0;
        ref_count = 0;
        last_output = 0;
      end else begin
        if (held && (!m_valid || {m_bit, m_sample, m_discontinuity} !==
                             {held_bit, held_tag, held_first}))
          $fatal(1, "output changed during backpressure cycle=%0d", cycle);
        if (rd < wr && advances >= born[rd] + 3 && !m_valid)
          $fatal(1, "missing exact-latency output cycle=%0d", cycle);
        if (m_valid) begin
          if (rd == wr) $fatal(1, "unexpected output cycle=%0d", cycle);
          if ({m_bit, m_sample, m_discontinuity} !== {bits[rd], tags[rd], boundaries[rd]})
            $fatal(1, "mismatch cycle=%0d tag=%h expected=%h", cycle, m_sample, tags[rd]);
          if (advances != born[rd] + 3)
            $fatal(
                1,
                "wrong advance latency cycle=%0d advances=%0d born=%0d",
                cycle,
                advances,
                born[rd]
            );
          if (m_ready) begin
            if (cycle < 120) begin
              exact_latency = exact_latency + 1;
            end
            if (last_output && m_discontinuity && last_output_tag !=
                            64'hffffffffffffffff && m_sample == last_output_tag + 64'd1)
              adjacent_boundaries = adjacent_boundaries + 1;
            last_output = 1;
            last_output_tag = m_sample;
            marked = marked + m_discontinuity;
            emitted = emitted + 1;
            rd = rd + 1;
          end
        end
        if (take) begin
          accepted = accepted + 1;
          if (count != ref_count) gap_accepts = gap_accepts + 1;
          ref_count  = count;
          ref_primed = 1;
          if (produce) begin
            if (wr == 8192) $fatal(1, "scoreboard overflow");
            bits[wr] = expected_bit;
            tags[wr] = expected_tag;
            boundaries[wr] = expected_first;
            ims[wr] = im;
            res[wr] = re;
            born[wr] = advances;
            wr = wr + 1;
          end
        end
        if (s_valid && !s_ready) stalls = stalls + 1;
        if (cycle < 100 && s_valid && !s_ready) $fatal(1, "lost full-rate throughput");
      end
      held = m_valid && !m_ready;
      held_bit = m_bit;
      held_tag = m_sample;
      held_first = m_discontinuity;
      if (!rst && !cancel && s_ready) advances = advances + 1;
      #1;
      if (blocked) begin
        if (pipeline_state !== before_state)
          $fatal(1, "pipeline/history changed during backpressure cycle=%0d", cycle);
        frozen = frozen + 1;
      end
      if (primed !== ref_primed || discontinuities !== ref_count)
        $fatal(
            1,
            "diagnostics mismatch cycle=%0d count=%0d expected=%0d",
            cycle,
            discontinuities,
            ref_count
        );
      // Observe 33-bit sums too: a sign-only output could hide magnitude loss.
      if (dut.sum_valid) begin
        idx = rd + (dut.decision_valid ? 1 : 0);
        if (idx >= wr || $signed(
                dut.arithmetic.im_reg_out1
            ) !== ims[idx] || $signed(
                dut.arithmetic.re_reg_out1
            ) !== res[idx])
          $fatal(1, "full-precision sum mismatch cycle=%0d", cycle);
      end
      cycle = cycle + 1;
    end
  endtask

  initial begin
    if (!$value$plusargs("VECTORS=%s", path)) $fatal(1, "missing VECTORS");
    fd = $fopen(path, "r");
    if (!fd) $fatal(1, "cannot open vectors");
    while (!$feof(
        fd
    )) begin
      rc = $fscanf(
          fd,
          "%d %d %d %h %d %h %d %d %d %d %d\n",
          op,
          ii,
          qq,
          tag,
          produce,
          expected_tag,
          expected_bit,
          expected_first,
          im,
          re,
          count
      );
      if (rc != 11) $fatal(1, "malformed vector fields=%0d", rc);
      if (op == 4 || op == 5) begin
        control_op = op - 2;
        op = 6;  // wait with ready=0 until the output is visibly held
        tick();
        while (!held) tick();
        op = control_op;
      end
      tick();
      while (op == 0 && !take) tick();
    end
    $fclose(fd);
    if (rd != wr || m_valid) $fatal(1, "undrained output");
    if (stalls == 0 || flushed == 0 || cancel_held == 0 || reset_held == 0 ||
            exact_latency < (IQ_SMOOTH ? 97 : 99) || gap_accepts < 1250 || marked < 1250 ||
            frozen == 0 || adjacent_boundaries == 0)
      $fatal(
          1,
          "coverage missing stalls=%0d flush=%0d cancel-held=%0d reset-held=%0d latency=%0d gaps=%0d marked=%0d frozen=%0d adjacent-boundaries=%0d"
                    ,
          stalls,
          flushed,
          cancel_held,
          reset_held,
          exact_latency,
          gap_accepts,
          marked,
          frozen,
          adjacent_boundaries
      );
    $display(
        "PASS discriminator smooth=%0d cycles=%0d accepted=%0d emitted=%0d stalls=%0d flushed=%0d cancel-held=%0d reset-held=%0d exact-latency=%0d gaps=%0d marked=%0d frozen=%0d adjacent-boundaries=%0d",
        IQ_SMOOTH, cycle, accepted, emitted, stalls, flushed, cancel_held, reset_held,
        exact_latency, gap_accepts, marked, frozen, adjacent_boundaries);
    $finish;
  end
  initial begin
    #1000000;
    $fatal(1, "timeout");
  end
endmodule
