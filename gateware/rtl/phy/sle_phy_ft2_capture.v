// SPDX-License-Identifier: AGPL-3.0-only
// Fixed 8-SPS acquisition. Samples in history are centered, band-limited ADC
// samples. Their physical labels include the FIR group-delay correction.
module sle_phy_ft2_capture (
    input wire clk,
    clear,
    search_enable,
    require_preamble,
    replay_enable,
    s_valid,
    input wire signed [15:0] s_i,
    s_q,
    input wire [9:0] in_idx,
    input wire [30:0] ref_r,
    ref_i,
    input wire [63:0] sync_word,
    output reg start,
    output reg [9:0] sync_tag,
    output reg signed [11:0] carrier_step,
    output reg [11:0] carrier_end_phase,
    output reg [3:0] carrier_shift,
    output reg noisy_sync,
    output reg replay_valid,
    output wire signed [15:0] replay_i,
    replay_q,
    output reg [9:0] replay_idx
);
  wire f_valid;
  wire signed [15:0] fi, fq;
  wire [9:0] ftag;
  sle_phy_ft2_channel_filter filter (
      .clk(clk),
      .clear(clear),
      .s_valid(s_valid),
      .s_i(s_i),
      .s_q(s_q),
      .in_idx(in_idx),
      .valid(f_valid),
      .i(fi),
      .q(fq),
      .tag(ftag)
  );

  function [2:0] reference_angle(input [1:0] dibit, input even_symbol);
    reg [1:0] quarter;
    begin
      case (dibit)
        2'b00:   quarter = 0;
        2'b01:   quarter = 3;
        2'b10:   quarter = 1;
        default: quarter = 2;
      endcase
      reference_angle = {quarter, 1'b0} + even_symbol;
    end
  endfunction

  // Each new filtered sample has one lag-one-symbol product. Correlate its
  // two sign rails at all 31 known differential positions (same sample
  // phase). A component match votes independently of the other component.
  reg signed [15:0] past_i[0:7], past_q[0:7];
  reg signed [31:0] ii, qq, iq, qi;
  (* use_dsp = "yes" *) reg signed [32:0] dr, di;
  reg [327:0] rail_r, rail_i;
  wire [7:0] preamble_match;
  genvar pre;
  for (pre = 34; pre <= 41; pre = pre + 1) begin : preamble
    assign preamble_match[pre-34] = !rail_r[8*pre-1] && rail_i[8*pre-1] == (pre % 2 == 0);
  end
  reg pre_group, pre_score;
  reg [8:0] write_addr, addr_p, addr_d, addr_group, addr_score;
  reg [9:0] tag_p, tag_d, tag_group, tag_score;
  reg valid_p, valid_d, valid_group, valid_score;
  reg [8:0] warm;
  integer n;
  always @(posedge clk) begin
    if (f_valid) begin
      for (n = 7; n > 0; n = n - 1) begin
        past_i[n] <= past_i[n-1];
        past_q[n] <= past_q[n-1];
      end
      past_i[0] <= fi;
      past_q[0] <= fq;
      ii <= fi * past_i[7];
      qq <= fq * past_q[7];
      iq <= fi * past_q[7];
      qi <= fq * past_i[7];
      addr_p <= write_addr;
      tag_p <= ftag;
    end
    if (valid_p) begin
      dr <= $signed({ii[31], ii}) + $signed({qq[31], qq});
      di <= $signed({qi[31], qi}) - $signed({iq[31], iq});
      addr_d <= addr_p;
      tag_d <= tag_p;
    end
    if (valid_d) begin
      pre_group <= warm == 328 && (&preamble_match);
      rail_r <= {rail_r[326:0], dr[32]};
      rail_i <= {rail_i[326:0], di[32]};
      addr_group <= addr_d;
      tag_group <= tag_d;
    end
    if (valid_group) begin
      pre_score  <= pre_group;
      addr_score <= addr_group;
      tag_score  <= tag_group;
    end
    if (clear) begin
      valid_p <= 0;
      valid_d <= 0;
      valid_group <= 0;
      valid_score <= 0;
      warm <= 0;
    end else begin
      valid_p <= f_valid;
      valid_d <= valid_p;
      valid_group <= valid_d && warm >= 256;
      valid_score <= valid_group;
      if (valid_d && warm != 328) warm <= warm + 1'b1;
    end
  end
  wire [1:0] votes[0:31];
  genvar k;
  for (k = 0; k < 31; k = k + 1) begin : diff_ref
    wire r, i;
    if (k == 0) begin
      assign r = dr[32];
      assign i = di[32];
    end else begin
      assign r = rail_r[8*k-1];
      assign i = rail_i[8*k-1];
    end
    assign votes[k] = {1'b0, r == ref_r[k]} + {1'b0, i == ref_i[k]};
  end
  assign votes[31] = 0;
  wire [3:0] group_score[0:7];
  for (k = 0; k < 8; k = k + 1) begin : group
    reg [3:0] sum;
    always @(posedge clk)
      if (valid_d)
        sum <= votes[4*k] + votes[4*k+1] + votes[4*k+2] + votes[4*k+3];
    assign group_score[k] = sum;
  end
  reg [5:0] score;
  always @(posedge clk)
    if (valid_group)
      score<=group_score[0]+group_score[1]+group_score[2]+group_score[3]
        +group_score[4]+group_score[5]+group_score[6]+group_score[7];

  // One eight-sample search window, ranked by component agreements. Use
  // the midpoint for equal scores, including the flat eight-phase NRZ case.
  localparam IDLE=0, RANK=1, READ=2, CORR=3, ANGLE=4, ROTATE=5,
             QUALITY=6, TEST_Q=7, INIT_PHASE=8, PUBLISH=9, CENTER=10,
             ALIGN=11, POWER=12;
  // A score of 48 selects at least 48 agreeing I/Q rails out of 62.
  // Only one peak from this window reaches CFO estimation and coherent Q.
  reg [3:0] state;
  reg [2:0] offset, best_first, best_last;
  reg [5:0] best_score;
  reg [8:0] first_addr, peak_addr;
  reg [9:0] first_tag, peak_tag;
  wire [ 3:0] mid = ({1'b0, best_first} + {1'b0, best_last} + 1'b1) >> 1;
  reg  [ 5:0] index;

  // At continuous input the oldest confirmation read is 248 sync
  // samples plus the eight-phase ranking window and the score pipeline
  // behind the writer. The subsequent stride-eight reads catch up. Body
  // replay starts less than 192 input samples behind the live writer.
  // Separate simple dual-port banks allow a candidate and the current
  // packet body to read on the same clock even when the ADC never stalls.
  reg  [ 8:0] read_addr;
  wire [31:0] read_iq;
  (* keep_hierarchy="yes" *) sle_phy_ft2_iq_history #(
      .OUTPUT_REG(1)
  ) confirmation_history (
      .clk(clk),
      .wr(f_valid),
      .wr_addr(write_addr),
      .wr_data({fi, fq}),
      .rd(1'b1),
      .rd_addr(read_addr),
      .rd_data(read_iq)
  );
  always @(posedge clk) begin
    if (clear) write_addr <= 0;
    else if (f_valid) write_addr <= write_addr + 1'b1;
  end
  reg replaying;
  reg [8:0] body_addr;
  reg [9:0] next_tag;
  wire read_body = replay_enable && replaying && body_addr != write_addr;
  (* keep_hierarchy="yes" *) sle_phy_ft2_iq_history replay_history (
      .clk(clk),
      .wr(f_valid),
      .wr_addr(write_addr),
      .wr_data({fi, fq}),
      .rd(read_body),
      .rd_addr(body_addr),
      .rd_data({replay_i, replay_q})
  );
  always @(posedge clk) begin
    replay_valid <= read_body;
    if (read_body) begin
      replay_idx <= next_tag;
      body_addr  <= body_addr + 1'b1;
      next_tag   <= next_tag + 1'b1;
    end
    if (clear) begin
      replaying <= 0;
      replay_valid <= 0;
    end else if (state == PUBLISH) begin
      replaying <= 1;
      replay_valid <= 0;
      body_addr <= peak_addr - 7;
      next_tag <= peak_tag - 7;
    end
  end

  // Despread the selected 32 samples. The eight possible known angles
  // need only swaps/signs and the pi/4 coefficient 90/128. A common
  // factor 1/2 provides headroom for arbitrary full-scale complex samples.
  reg [63:0] word_shift;
  reg [2:0] angle, read_angle;
  always @(posedge clk) read_angle <= angle;
  wire signed [15:0] yi = read_iq[31:16], yq = read_iq[15:0];
  wire signed [16:0] ys = $signed(yi) + $signed(yq), yd = $signed(yq) - $signed(yi);
  function signed [24:0] times90(input signed [16:0] x);
    reg signed [20:0] times9;
    begin
      times9  = (x <<< 3) + x;
      times90 = (times9 <<< 3) + (times9 <<< 1);
    end
  endfunction
  wire signed [24:0] scaled_s = times90(ys), scaled_d = times90(yd);
  wire signed [15:0] sum45 = scaled_s >>> 8, dif45 = scaled_d >>> 8;
  reg signed [15:0] z_i, z_q;
  always @(posedge clk) begin
    case (read_angle)
      0: begin
        z_i <= yi >>> 1;
        z_q <= yq >>> 1;
      end
      1: begin
        z_i <= sum45;
        z_q <= dif45;
      end
      2: begin
        z_i <= yq >>> 1;
        z_q <= -(yi >>> 1);
      end
      3: begin
        z_i <= dif45;
        z_q <= -sum45;
      end
      4: begin
        z_i <= -(yi >>> 1);
        z_q <= -(yq >>> 1);
      end
      5: begin
        z_i <= -sum45;
        z_q <= -dif45;
      end
      6: begin
        z_i <= -(yq >>> 1);
        z_q <= yi >>> 1;
      end
      default: begin
        z_i <= -dif45;
        z_q <= sum45;
      end
    endcase
  end
  (* ram_style = "distributed" *) reg [31:0] block_iq[0:31];
  reg signed [18:0] group_i, group_q;
  reg signed [15:0] previous_group_i, previous_group_q;
  wire signed [18:0] next_group_i = group_i + z_i, next_group_q = group_q + z_q;
  reg signed [15:0] group_mean_i, group_mean_q;
  reg [5:0] returned;
  reg issued, ram_valid, read_valid, mean_valid;
  reg lag_valid;
  reg signed [32:0] slope_r, slope_i;
  reg signed [20:0] vec_x, vec_y;
  reg signed [12:0] vec_angle;
  reg [3:0] iteration;
  function signed [12:0] atan_step(input [3:0] idx);
    case (idx)
      0: atan_step = 512;
      1: atan_step = 302;
      2: atan_step = 160;
      3: atan_step = 81;
      4: atan_step = 41;
      5: atan_step = 20;
      6: atan_step = 10;
      7: atan_step = 5;
      8: atan_step = 3;
      9: atan_step = 1;
      default: atan_step = 1;
    endcase
  endfunction

  reg  [11:0] oscillator;
  wire [ 6:0] osc_addr = oscillator[11:5] + oscillator[4];
  wire signed [8:0] coeff_c, coeff_s;
  sle_phy_ft2_cosine cx (
      osc_addr,
      coeff_c
  );
  sle_phy_ft2_cosine sx (
      7'd32 - osc_addr,
      coeff_s
  );
  reg square_cycle, rotated_valid, square_valid;
  reg signed [21:0] acc_i, acc_q;
  reg  [36:0] energy;
  reg  [43:0] mag2;
  wire [31:0] mean_energy = energy[36:5];
  wire [46:0] quality_lhs = ({3'd0, mag2} << 2) + mag2;
  wire [43:0] quality_rhs = ({7'd0, energy} << 6) + ({7'd0, energy} << 3);
  wire [43:0] noisy_limit = ({7'd0, energy} << 5) - ({7'd0, energy} << 2);
  wire signed [15:0] x, y;
  assign {x, y} = block_iq[index[4:0]];
  reg signed [24:0] operand_a[0:3];
  reg signed [17:0] operand_b[0:3];
  // READ correlates adjacent means; ROTATE alternates complex rotation and
  // input power. QUALITY uses a*a = a*unsigned(a[16:0]) + (a*signed(a[21:17]) << 17).
  always @* begin
    case (state)
      ROTATE: begin
        operand_a[0] = x;
        operand_a[1] = y;
        operand_a[2] = y;
        operand_a[3] = x;
        operand_b[0] = square_cycle ? x : $signed(coeff_c);
        operand_b[1] = square_cycle ? y : $signed(coeff_s);
        operand_b[2] = coeff_c;
        operand_b[3] = coeff_s;
      end
      QUALITY: begin
        operand_a[0] = acc_i;
        operand_a[1] = acc_q;
        operand_a[2] = acc_i;
        operand_a[3] = acc_q;
        operand_b[0] = $signed({1'b0, acc_i[16:0]});
        operand_b[1] = $signed({1'b0, acc_q[16:0]});
        operand_b[2] = $signed(acc_i[21:17]);
        operand_b[3] = $signed(acc_q[21:17]);
      end
      default: begin
        operand_a[0] = group_mean_i;
        operand_a[1] = group_mean_q;
        operand_a[2] = group_mean_q;
        operand_a[3] = group_mean_i;
        operand_b[0] = previous_group_i;
        operand_b[1] = previous_group_q;
        operand_b[2] = previous_group_i;
        operand_b[3] = previous_group_q;
      end
    endcase
  end
  wire signed [42:0] product[0:3];
  for (k = 0; k < 4; k = k + 1) begin : confirmation_mult
    // A physical boundary prevents synthesis from duplicating the multiply
    // into each downstream MAC that consumes its registered result.
    (* keep_hierarchy="yes" *)
    sle_phy_ft2_product multiplier (
        .clk(clk),
        .a  (operand_a[k]),
        .b  (operand_b[k]),
        .p  (product[k])
    );
  end
  // Keep both additions modulo 2**33, including full-scale products.
  (* use_dsp = "yes" *) wire [32:0] slope_delta_r = product[0][32:0] + product[1][32:0];
  (* use_dsp = "yes" *) wire [32:0] slope_delta_i = product[2][32:0] - product[3][32:0];
  (* use_dsp = "yes" *) wire [32:0] slope_next_r = slope_r + slope_delta_r;
  (* use_dsp = "yes" *) wire [32:0] slope_next_i = slope_i + slope_delta_i;
  wire signed [25:0] rotated_i = $signed(product[0][24:0]) + $signed(product[1][24:0]);
  wire signed [25:0] rotated_q = $signed(product[2][24:0]) - $signed(product[3][24:0]);
  wire [43:0] squared_magnitude = (product[0] + product[1]) + ((product[2] + product[3]) <<< 17);

  // Reserve two magnitude bits for the 1.647 CORDIC gain and diagonal input.
  // Scale both rails together, in groups of four bits, before sign folding.
  wire signed [32:0] vx = state == CORR ? slope_r : $signed(acc_i);
  wire signed [32:0] vy = state == CORR ? slope_i : $signed(acc_q);
  wire [31:0] significant = (vx[31:0] ^ {32{vx[32]}}) | (vy[31:0] ^ {32{vy[32]}});
  wire [31:0] norm16 = |significant[31:16] ? significant : significant << 16;
  wire [31:0] norm8 = |norm16[31:24] ? norm16 : norm16 << 8;
  wire [4:0] norm_shift = {~|significant[31:16], ~|norm16[31:24], ~|norm8[31:28], 2'b0};
  wire signed [32:0] normalized_x = vx <<< norm_shift, normalized_y = vy <<< norm_shift;
  wire signed [20:0] initial_x = $signed(normalized_x[32:14]);
  wire signed [20:0] initial_y = $signed(normalized_y[32:14]);
  // Share each CORDIC adder across both rotation directions. The low
  // bit creates the subtraction carry-in without changing the 21-bit wrap.
  wire signed [20:0] step_x = vec_y >>> iteration;
  wire signed [20:0] step_y = vec_x >>> iteration;
  wire signed [12:0] step_angle = atan_step(iteration);
  wire subtract_x = vec_y[20];
  wire subtract_y = !subtract_x;
  wire [21:0] next_x = {vec_x, 1'b1} + {step_x ^ {21{subtract_x}}, subtract_x};
  wire [21:0] next_y = {vec_y, 1'b1} + {step_y ^ {21{subtract_y}}, subtract_y};
  wire [13:0] next_angle = {vec_angle, 1'b1} + {step_angle ^ {13{subtract_x}}, subtract_x};
  always @(posedge clk) begin
    if (read_valid) block_iq[returned[4:0]] <= {z_i, z_q};
  end
  always @(posedge clk) begin
    start <= 0;
    issued <= state == READ && index < 32;
    ram_valid <= issued;
    read_valid <= ram_valid;
    mean_valid <= read_valid && returned >= 8 && returned[2:0] == 7;
    lag_valid <= mean_valid;
    rotated_valid <= state == ROTATE && index < 32 && !square_cycle;
    square_valid <= state == ROTATE && index < 32 && square_cycle;
    if (read_valid) begin
      if (returned[2:0] == 7) begin
        previous_group_i <= group_mean_i;
        previous_group_q <= group_mean_q;
        group_mean_i <= next_group_i[18:3];
        group_mean_q <= next_group_q[18:3];
        group_i <= 0;
        group_q <= 0;
      end else begin
        group_i <= next_group_i;
        group_q <= next_group_q;
      end
      returned <= returned + 1'b1;
    end
    if (lag_valid) begin
      slope_r <= slope_next_r;
      slope_i <= slope_next_i;
    end
    if (rotated_valid) begin
      acc_i <= acc_i + (rotated_i >>> 7);
      acc_q <= acc_q + (rotated_q >>> 7);
    end
    if (square_valid) energy <= energy + product[0][31:0] + product[1][31:0];
    if (clear) begin
      state <= IDLE;
      start <= 0;
      read_valid <= 0;
      lag_valid <= 0;
      issued <= 0;
      ram_valid <= 0;
      mean_valid <= 0;
      rotated_valid <= 0;
      square_valid <= 0;
    end else
      case (state)
        IDLE:
        if (search_enable && valid_score && (!require_preamble || pre_score) && score >= 48) begin
          first_addr <= addr_score;
          first_tag <= tag_score;
          best_score <= score;
          best_first <= 0;
          best_last <= 0;
          offset <= 1;
          state <= RANK;
        end
        RANK:
        if (valid_score) begin
          if (!require_preamble || pre_score) begin
            if (score > best_score) begin
              best_score <= score;
              best_first <= offset;
              best_last  <= offset;
            end else if (score == best_score && offset == best_last + 1'b1) best_last <= offset;
          end
          offset <= offset + 1'b1;
          if (offset == 7) state <= CENTER;
        end
        CENTER: begin
          peak_addr <= first_addr + mid;
          peak_tag <= first_tag + mid;
          read_addr <= first_addr + mid - 248;
          word_shift <= sync_word;
          index <= 0;
          returned <= 0;
          slope_r <= 0;
          slope_i <= 0;
          group_i <= 0;
          group_q <= 0;
          state <= READ;
        end
        READ: begin
          if (index < 32) begin
            angle <= reference_angle(word_shift[1:0], !index[0]);
            word_shift <= word_shift >> 2;
            read_addr <= read_addr + 8;
            index <= index + 1'b1;
          end else if (returned == 32 && !mean_valid && !lag_valid) state <= CORR;
        end
        CORR, INIT_PHASE: begin
          vec_x <= vx[32] ? -initial_x : initial_x;
          vec_y <= vx[32] ? -initial_y : initial_y;
          vec_angle <= vx[32] ? (vy[32] ? -13'sd2048 : 13'sd2048) : 0;
          iteration <= 0;
          state <= state == CORR ? ANGLE : ALIGN;
        end
        ANGLE, ALIGN: begin
          if (iteration < 11) begin
            vec_x <= next_x[21:1];
            vec_y <= next_y[21:1];
            vec_angle <= next_angle[13:1];
            iteration <= iteration + 1'b1;
          end else if (state == ANGLE) begin
            carrier_step <= (vec_angle + 13'sd4) >>> 3;
            index <= 0;
            oscillator <= 0;
            square_cycle <= 0;
            acc_i <= 0;
            acc_q <= 0;
            energy <= 0;
            state <= ROTATE;
          end else begin
            carrier_end_phase <= vec_angle + ((carrier_step <<< 5) - carrier_step);
            state <= PUBLISH;
          end
        end
        ROTATE: begin
          if (index < 32) begin
            square_cycle <= !square_cycle;
            if (square_cycle) begin
              oscillator <= oscillator + carrier_step;
              index <= index + 1'b1;
            end
          end else if (!square_valid) state <= QUALITY;
        end
        QUALITY: state <= POWER;
        POWER: begin
          mag2  <= squared_magnitude;
          state <= TEST_Q;
        end
        TEST_Q: begin
          // Q = 7/8 corresponds to roughly 8.5 dB signal-to-error power.
          // Reduce timing bandwidth when the sync error exceeds this level.
          noisy_sync <= mag2 < noisy_limit;
          carrier_shift <= 0;
          for (n = 1; n <= 10; n = n + 1)
          if (mean_energy >= (32'd1 << (2 * (n + 4)))) carrier_shift <= n;
          state <= energy != 0 && quality_lhs >= quality_rhs ? INIT_PHASE : IDLE;
        end
        PUBLISH: begin
          sync_tag <= peak_tag - 248;
          start <= 1;
          state <= IDLE;
        end
        default: state <= IDLE;
      endcase
  end
endmodule
