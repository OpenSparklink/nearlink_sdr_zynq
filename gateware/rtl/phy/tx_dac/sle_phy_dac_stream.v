// SPDX-License-Identifier: AGPL-3.0-only
// Single-frame DAC transport: immediate after prefill, or gated to start at an
// exact shared l_clk RX pair count. See verification/fpga/phy/tx_chain/CONTRACT.md.
// ADI FIFO is external and unmodified. No physical RF completion/mute guarantee.
module sle_phy_dac_stream #(
    parameter integer TIME_WIDTH = 32,
    parameter integer ID_WIDTH = 16,
    parameter integer EPOCH_WIDTH = 16,
    // LMAC candidate identity follows the existing held job bundle. A take fact
    // is produced only by the DAC consumer, never by the source FIFO write.
    parameter integer FRAME_TAG = 1
) (
    input wire s_clk,
    input wire dac_clk,
    input wire resetn,
    output wire dac_resetn,
    input wire job_begin,
    output wire job_ready,
    input wire [EPOCH_WIDTH-1:0] job_epoch,
    input wire [ID_WIDTH-1:0] job_id,
    input wire [ID_WIDTH-1:0] job_frame_id,
    input wire [16:0] job_samples,
    input wire source_profile_ok,
    // Gate fields are held with the job like epoch/id. now is the RX pair
    // count on the same l_clk as dac_clk; now_valid drops when it is unusable.
    input wire job_gate,
    input wire [TIME_WIDTH-1:0] job_gate_time,
    input wire [TIME_WIDTH-1:0] now,
    input wire now_valid,
    output reg [TIME_WIDTH-1:0] result_first_time,
    output reg [TIME_WIDTH-1:0] first_time_d,
    input wire cancel,
    output wire producer_cancel,
    output reg job_reject,
    input wire s_valid,
    output wire s_ready,
    input wire signed [15:0] s_i,
    input wire signed [15:0] s_q,
    input wire s_last,
    output wire busy,
    output reg done,
    output reg result_valid,
    output reg [3:0] result_code,
    output reg [EPOCH_WIDTH-1:0] result_epoch,
    output reg [ID_WIDTH-1:0] result_job_id,
    output reg [16:0] result_samples,
    output reg [16:0] source_samples,
    output reg source_last_accepted,
    output reg sink_ack,
    output reg flush_complete,
    output reg unknown,
    input wire dac_tick,
    input wire dac_profile_ok,
    output wire signed [15:0] dac_i,
    output wire signed [15:0] dac_q,
    output wire dac_take,
    output wire frame_take_valid,
    output wire [ID_WIDTH-1:0] frame_take_id,
    output wire dac_last,
    output wire [16:0] dac_index,
    output wire dac_active,
    output wire dac_expect_sample,
    // DAC sharing: running = emitting a frame; starting = would take
    // its first sample on this tick if given one. Waiting for a gate is neither.
    output wire dac_running,
    output wire dac_starting,
    output reg [16:0] sink_samples,
    output reg sink_last_consumed,
    output reg [EPOCH_WIDTH-1:0] sink_epoch,
    output reg [ID_WIDTH-1:0] sink_job_id
);
  localparam [3:0] OK = 0, CANCELED = 1, SOURCE_COUNT = 2, UNDERRUN = 3, SINK_COUNT = 4,
        PROFILE = 5, CADENCE = 6, CLOCK = 7, RESULT = 8, LATE = 9;
  localparam [3:0] S_STOP = 0, S_CAPTURE = 1, S_RESET = 2, S_RELEASE = 3, S_SETTLE = 4,
        S_IDLE = 5, S_PREFILL = 6, S_RUN = 7;
  localparam [3:0] D_LOCK = 0, D_RESET = 1, D_RELEASE = 2, D_READY = 3, D_CAPTURE = 4,
        D_PREFILL = 5, D_FIRST = 6, D_RUN = 7, D_TERMINAL = 8;
  (* ASYNC_REG="TRUE" *) reg [1:0] srst_sync, drst_sync;
  always @(posedge s_clk or negedge resetn)
    if (!resetn) srst_sync <= 0;
    else srst_sync <= {srst_sync[0], 1'b1};
  always @(posedge dac_clk or negedge resetn)
    if (!resetn) drst_sync <= 0;
    else drst_sync <= {drst_sync[0], 1'b1};
  wire srstn = srst_sync[1], drstn = drst_sync[1];
  assign dac_resetn = drstn;
  reg [3:0] s_state, d_state;
  reg stop_req_s, arm_req_s, flush_req_s;
  reg stop_ack_d, flush_ack_d, terminal_d;
  reg fifo_s_release, fifo_d_release, halt_s, job_live;
  reg [EPOCH_WIDTH-1:0] epoch_hold_s;
  reg [ID_WIDTH-1:0] id_hold_s;
  reg [TIME_WIDTH-1:0] gate_time_hold_s, gate_time_d;
  reg [ID_WIDTH-1:0] frame_hold_s, frame_id_d;
  reg gate_hold_s, gate_d;
  reg [16:0] expected_hold_s, expected_d;
  reg [3:0] source_code, sink_code;
  reg [3:0] settle_s, reset_age_d;
  reg cancel_seen, arm_seen_d, sink_job_valid, expect_tick_d;
  (* ASYNC_REG="TRUE" *) reg [1:0] stop_sync_d, arm_sync_d, flush_sync_d;
  (* ASYNC_REG="TRUE" *) reg [1:0] stop_ack_sync_s, flush_ack_sync_s, terminal_sync_s;
  reg probe_req_s, probe_ack_d, probe_seen_d;
  (* ASYNC_REG="TRUE" *) reg [1:0] probe_req_sync_d, probe_ack_sync_s;
  reg [7:0] probe_age_s;
  reg [5:0] probe_age_d;
  wire clock_stalled_s = probe_age_s == 8'hff && probe_ack_sync_s[1] != probe_req_s;
  wire clock_stalled_d = probe_age_d == 6'd63;
  always @(posedge s_clk or negedge srstn) begin
    if (!srstn) begin
      stop_ack_sync_s <= 0;
      flush_ack_sync_s <= 0;
      terminal_sync_s <= 0;
      probe_ack_sync_s <= 0;
      probe_req_s <= 0;
      probe_age_s <= 0;
    end else begin
      stop_ack_sync_s  <= {stop_ack_sync_s[0], stop_ack_d};
      flush_ack_sync_s <= {flush_ack_sync_s[0], flush_ack_d};
      terminal_sync_s  <= {terminal_sync_s[0], terminal_d};
      probe_ack_sync_s <= {probe_ack_sync_s[0], probe_ack_d};
      if (probe_ack_sync_s[1] == probe_req_s) begin
        probe_req_s <= ~probe_req_s;
        probe_age_s <= 0;
      end else if (probe_age_s != 8'hff) probe_age_s <= probe_age_s + 1'b1;
    end
  end
  always @(posedge dac_clk or negedge drstn) begin
    if (!drstn) begin
      stop_sync_d <= 0;
      arm_sync_d <= 0;
      flush_sync_d <= 0;
      probe_req_sync_d <= 0;
      probe_ack_d <= 0;
      probe_seen_d <= 0;
      probe_age_d <= 0;
    end else begin
      stop_sync_d <= {stop_sync_d[0], stop_req_s};
      arm_sync_d <= {arm_sync_d[0], arm_req_s};
      flush_sync_d <= {flush_sync_d[0], flush_req_s};
      probe_req_sync_d <= {probe_req_sync_d[0], probe_req_s};
      probe_ack_d <= probe_req_sync_d[1];
      if (probe_req_sync_d[1] != probe_seen_d) begin
        probe_seen_d <= probe_req_sync_d[1];
        probe_age_d  <= 0;
      end else if (probe_age_d != 63) probe_age_d <= probe_age_d + 1'b1;
    end
  end
  wire fifo_s_ready, fifo_d_valid, fifo_d_empty, fifo_s_full;
  wire [31:0] fifo_data;
  wire fifo_last;
  wire [6:0] fifo_room, fifo_level;
  wire source_live = (s_state == S_PREFILL || s_state == S_RUN) && !halt_s;
  wire source_accept = source_live && srstn && !cancel && source_profile_ok && !clock_stalled_s &&
        !terminal_sync_s[1] && source_samples < expected_hold_s;
  assign s_ready = source_accept && fifo_s_ready;
  wire source_bad_last = s_last != (source_samples == expected_hold_s - 1'b1);
  wire fifo_write = s_valid && s_ready && !source_bad_last;
  wire stop_pending_d = stop_sync_d[1] != stop_ack_d;
  wire consume_state = d_state == D_FIRST || d_state == D_RUN;
  // A gated job emits its first sample only on the tick where now==T.
  // Deadlines are less than half a counter period from now. At equality
  // the prefill state has already missed the first eligible edge.
  wire signed [TIME_WIDTH-1:0] gate_diff = now - gate_time_d;
  wire release_ok = !gate_d || d_state != D_FIRST || (now_valid && gate_diff == 0);
  wire gate_late = gate_d &&
        (!now_valid || (gate_diff > 0 || (gate_diff == 0 && d_state != D_FIRST)));
  wire cadence_ok = d_state != D_RUN || dac_tick == expect_tick_d;
  wire sink_bad_last = fifo_last != (sink_samples == expected_d - 1'b1);
  assign dac_active = consume_state && drstn && !stop_pending_d && !flush_sync_d[1] &&
        dac_profile_ok && !clock_stalled_d;
  // A gated job owns the DAC before its first sample is due.
  assign dac_expect_sample = dac_active && release_ok;
  assign dac_take = dac_expect_sample && dac_tick && cadence_ok && fifo_d_valid && !sink_bad_last;
  assign dac_running = dac_active && d_state == D_RUN;
  assign dac_starting = dac_active && d_state == D_FIRST && fifo_d_valid && release_ok;
  assign dac_i = dac_take ? fifo_data[15:0] : 16'sd0;
  assign dac_q = dac_take ? fifo_data[31:16] : 16'sd0;
  assign dac_last = dac_take && fifo_last;
  assign dac_index = sink_samples;
  assign frame_take_valid = FRAME_TAG && dac_take && sink_samples == 0;
  assign frame_take_id = FRAME_TAG ? frame_id_d : {ID_WIDTH{1'b0}};
  util_axis_fifo #(
      .DATA_WIDTH(32),
      .ADDRESS_WIDTH(7),
      .ASYNC_CLK(1),
      .M_AXIS_REGISTERED(1),
      .TLAST_EN(1),
      .TKEEP_EN(0),
      .REMOVE_NULL_BEAT_EN(0)
  ) fifo (
      .s_axis_aclk(s_clk),
      .s_axis_aresetn(srstn && fifo_s_release),
      .s_axis_ready(fifo_s_ready),
      .s_axis_valid(fifo_write),
      .s_axis_data({s_q, s_i}),
      .s_axis_tkeep(4'hf),
      .s_axis_tlast(s_last),
      .s_axis_room(fifo_room),
      .s_axis_full(fifo_s_full),
      .s_axis_almost_full(),
      .m_axis_aclk(dac_clk),
      .m_axis_aresetn(drstn && fifo_d_release),
      .m_axis_ready(dac_take),
      .m_axis_valid(fifo_d_valid),
      .m_axis_data(fifo_data),
      .m_axis_tkeep(),
      .m_axis_tlast(fifo_last),
      .m_axis_level(fifo_level),
      .m_axis_empty(fifo_d_empty),
      .m_axis_almost_empty()
  );
  assign busy = s_state != S_IDLE;
  assign job_ready = srstn && s_state == S_IDLE && !cancel;
  assign producer_cancel = !srstn || halt_s || cancel;
  wire [16:0] prefill_s = expected_hold_s < 17'd16 ? expected_hold_s : 17'd16;
  wire [16:0] prefill_d = expected_d < 17'd16 ? expected_d : 17'd16;
  wire [ 7:0] available_d = {1'b0, fifo_level} + {7'd0, fifo_d_valid};
  always @(posedge s_clk or negedge srstn) begin
    if (!srstn) begin
      s_state <= S_STOP;
      stop_req_s <= 1;
      arm_req_s <= 0;
      flush_req_s <= 0;
      fifo_s_release <= 0;
      halt_s <= 1;
      job_live <= 0;
      cancel_seen <= 0;
      epoch_hold_s <= 0;
      id_hold_s <= 0;
      frame_hold_s <= 0;
      expected_hold_s <= 0;
      source_code <= OK;
      gate_hold_s <= 0;
      gate_time_hold_s <= 0;
      result_first_time <= 0;
      source_samples <= 0;
      source_last_accepted <= 0;
      settle_s <= 0;
      job_reject <= 0;
      done <= 0;
      result_valid <= 0;
      result_code <= OK;
      result_epoch <= 0;
      result_job_id <= 0;
      result_samples <= 0;
      sink_ack <= 0;
      flush_complete <= 0;
      unknown <= 0;
    end else begin
      cancel_seen <= cancel;
      job_reject <= 0;
      done <= 0;
      if (busy && clock_stalled_s) unknown <= 1;
      if (fifo_write) begin
        source_samples <= source_samples + 1'b1;
        if (s_last) source_last_accepted <= 1;
      end
      case (s_state)
        S_IDLE: begin
          if (cancel && !cancel_seen) begin
            halt_s <= 1;
            stop_req_s <= ~stop_req_s;
            sink_ack <= 0;
            flush_complete <= 0;
            s_state <= S_STOP;
            job_live <= 0;
          end else if (job_begin && job_ready) begin
            if (!source_profile_ok || job_samples == 0 || job_samples > 17'd65944 ||
                            job_epoch == 0 || job_id == 0)
              job_reject <= 1;
            else begin
              epoch_hold_s <= job_epoch;
              id_hold_s <= job_id;
              frame_hold_s <= FRAME_TAG ? job_frame_id : {ID_WIDTH{1'b0}};
              expected_hold_s <= job_samples;
              gate_hold_s <= job_gate;
              gate_time_hold_s <= job_gate_time;
              source_samples <= 0;
              source_last_accepted <= 0;
              source_code <= OK;
              result_valid <= 0;
              job_live <= 1;
              halt_s <= 0;
              sink_ack <= 0;
              flush_complete <= 0;
              unknown <= 0;
              s_state <= S_PREFILL;
            end
          end
        end
        S_PREFILL, S_RUN: begin
          if (cancel || !source_profile_ok || clock_stalled_s ||
                        (s_valid && s_ready && source_bad_last) || terminal_sync_s[1]) begin
            if (cancel) source_code <= CANCELED;
            else if (!source_profile_ok) source_code <= PROFILE;
            else if (clock_stalled_s) source_code <= CLOCK;
            else if (s_valid && s_ready && source_bad_last) source_code <= SOURCE_COUNT;
            halt_s <= 1;
            stop_req_s <= ~stop_req_s;
            sink_ack <= 0;
            s_state <= S_STOP;
          end else if (s_state == S_PREFILL && source_samples >= prefill_s) begin
            arm_req_s <= ~arm_req_s;
            s_state   <= S_RUN;
          end
        end
        S_STOP:
        if (stop_ack_sync_s[1] == stop_req_s) begin
          sink_ack <= 1;
          s_state  <= S_CAPTURE;
        end
        S_CAPTURE: begin
          // Sink bundle was held before stop ACK; one further source edge.
          if (job_live) begin
            result_epoch <= epoch_hold_s;
            result_job_id <= id_hold_s;
            result_samples <= sink_samples;
            result_first_time <= first_time_d;
            if (sink_epoch != epoch_hold_s || sink_job_id != id_hold_s ||
                            sink_samples > expected_hold_s)
              result_code <= RESULT;
            else if (source_code != OK) result_code <= source_code;
            else if (sink_code != OK) result_code <= sink_code;
            else if (!source_last_accepted || !sink_last_consumed || source_samples !=
                                 expected_hold_s || sink_samples != expected_hold_s)
              result_code <= RESULT;
            else result_code <= OK;
          end
          fifo_s_release <= 0;
          flush_req_s <= 1;
          s_state <= S_RESET;
        end
        S_RESET:
        if (flush_ack_sync_s[1]) begin
          flush_req_s <= 0;
          s_state <= S_RELEASE;
        end
        S_RELEASE:
        if (!flush_ack_sync_s[1]) begin
          fifo_s_release <= 1;
          settle_s <= 0;
          s_state <= S_SETTLE;
        end
        S_SETTLE: begin
          if (settle_s < 6) settle_s <= settle_s + 1'b1;
          else if (fifo_room == 7'h7f && !fifo_s_full && !terminal_sync_s[1] &&
                             !clock_stalled_s) begin
            flush_complete <= 1;
            unknown <= 0;
            halt_s <= 0;
            s_state <= S_IDLE;
            if (job_live) begin
              result_valid <= 1;
              done <= result_code == OK;
            end
            job_live <= 0;
          end
        end
        default: begin
          halt_s <= 1;
          stop_req_s <= ~stop_req_s;
          s_state <= S_STOP;
        end
      endcase
    end
  end
  always @(posedge dac_clk or negedge drstn) begin
    if (!drstn) begin
      d_state <= D_LOCK;
      stop_ack_d <= 0;
      flush_ack_d <= 0;
      terminal_d <= 0;
      fifo_d_release <= 0;
      arm_seen_d <= 0;
      reset_age_d <= 0;
      expect_tick_d <= 0;
      sink_samples <= 0;
      sink_last_consumed <= 0;
      sink_epoch <= 0;
      sink_job_id <= 0;
      frame_id_d <= 0;
      expected_d <= 0;
      sink_code <= CANCELED;
      sink_job_valid <= 0;
      gate_d <= 0;
      gate_time_d <= 0;
      first_time_d <= 0;
    end else if (stop_pending_d) begin
      // Stop can precede arm capture. Held context still identifies this job.
      if (!sink_job_valid || sink_epoch != epoch_hold_s || sink_job_id != id_hold_s) begin
        sink_epoch <= epoch_hold_s;
        sink_job_id <= id_hold_s;
        expected_d <= expected_hold_s;
        sink_samples <= 0;
        sink_last_consumed <= 0;
        sink_code <= CANCELED;
      end else if (!terminal_d) sink_code <= CANCELED;
      terminal_d <= 1;
      stop_ack_d <= stop_sync_d[1];
      d_state <= D_LOCK;
    end else if (flush_sync_d[1]) begin
      fifo_d_release <= 0;
      terminal_d <= 0;
      sink_job_valid <= 0;
      arm_seen_d <= arm_sync_d[1];
      d_state <= D_RESET;
      if (d_state != D_RESET) reset_age_d <= 0;
      else if (reset_age_d < 4) reset_age_d <= reset_age_d + 1'b1;
      else flush_ack_d <= 1;
    end else if (d_state == D_RESET) begin
      fifo_d_release <= 1;
      reset_age_d <= 0;
      arm_seen_d <= arm_sync_d[1];
      d_state <= D_RELEASE;
    end else if (d_state == D_RELEASE) begin
      arm_seen_d <= arm_sync_d[1];
      if (reset_age_d < 6) reset_age_d <= reset_age_d + 1'b1;
      else if (fifo_d_empty && !fifo_d_valid) begin
        flush_ack_d <= 0;
        d_state <= D_READY;
      end
    end
        else if ((d_state == D_PREFILL || consume_state) &&
                 (!dac_profile_ok || clock_stalled_d)) begin
      terminal_d <= 1;
      sink_code <= !dac_profile_ok ? PROFILE : CLOCK;
      d_state <= D_TERMINAL;
    end else
      case (d_state)
        D_LOCK: arm_seen_d <= arm_sync_d[1];
        D_READY:
        if (arm_sync_d[1] != arm_seen_d) begin
          arm_seen_d <= arm_sync_d[1];
          d_state <= D_CAPTURE;
        end
        D_CAPTURE: begin
          sink_epoch <= epoch_hold_s;
          sink_job_id <= id_hold_s;
          frame_id_d <= frame_hold_s;
          expected_d <= expected_hold_s;
          sink_samples <= 0;
          sink_last_consumed <= 0;
          sink_code <= OK;
          terminal_d <= 0;
          sink_job_valid <= 1;
          gate_d <= gate_hold_s;
          gate_time_d <= gate_time_hold_s;
          first_time_d <= {TIME_WIDTH{1'b1}};
          if (!dac_profile_ok || expected_hold_s == 0 || expected_hold_s > 65944 ||
                        epoch_hold_s == 0 || id_hold_s == 0) begin
            sink_code <= PROFILE;
            terminal_d <= 1;
            d_state <= D_TERMINAL;
          end else d_state <= D_PREFILL;
        end
        D_PREFILL: begin
          // Never emit late: missing the deadline terminates silently.
          if (gate_late) begin
            sink_code <= LATE;
            terminal_d <= 1;
            d_state <= D_TERMINAL;
          end else if ({9'd0, available_d} >= prefill_d && fifo_d_valid) d_state <= D_FIRST;
        end
        D_FIRST, D_RUN: begin
          if (!cadence_ok) begin
            sink_code <= CADENCE;
            terminal_d <= 1;
            d_state <= D_TERMINAL;
          end else if (d_state == D_FIRST && gate_late) begin
            sink_code <= LATE;
            terminal_d <= 1;
            d_state <= D_TERMINAL;
          end else
          if (d_state == D_FIRST && !release_ok) begin
          end else begin
            if (d_state == D_RUN) expect_tick_d <= ~expect_tick_d;
            if (dac_tick) begin
              if (!fifo_d_valid) begin
                sink_code <= UNDERRUN;
                terminal_d <= 1;
                d_state <= D_TERMINAL;
              end else if (sink_bad_last) begin
                sink_code <= SINK_COUNT;
                terminal_d <= 1;
                d_state <= D_TERMINAL;
              end else begin
                sink_samples <= sink_samples + 1'b1;
                expect_tick_d <= 0;
                d_state <= D_RUN;
                if (d_state == D_FIRST) first_time_d <= now;
                if (fifo_last) begin
                  sink_last_consumed <= 1;
                  terminal_d <= 1;
                  sink_code <= OK;
                  d_state <= D_TERMINAL;
                end
              end
            end
          end
        end
        default: begin
        end
      endcase
  end
endmodule
