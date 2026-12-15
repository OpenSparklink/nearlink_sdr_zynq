// SPDX-License-Identifier: AGPL-3.0-only
// One event at a time. The launch ACK holds the chosen frame and timestamp.
// The coordinator's format toggle returns a separate, terminal observation.
// Freeze may cancel even on the fire edge; cancellation overrides the FSM.
module sle_io_event_fsm #(
    parameter integer SECURITY_ENABLED = 0
) (
    input wire s_axi_aclk,
    input wire s_axi_aresetn,
    input wire l_clk,
    input wire source_resetn,
    input wire start_event,
    input wire cancel_event,
    input wire freeze,
    input wire abort_event,
    input wire instant_block_cpu,
    input wire clock_fault_cpu,
    input wire [2:0] action,
    input wire coord_ready,
    input wire coord_failed,
    input wire coord_idle,
    input wire preparation_late,
    output reg coord_start,
    output reg coord_close,
    output reg fire_cpu,
    output reg permit_cpu,
    output reg cancel_tx,
    input wire tx_quiet,
    input wire result_valid,
    input wire taken,
    input wire completed_long_reply,
    input wire [7:0] result_code,
    output wire result_fault,
    output wire first_prepared,
    // Launch selection and terminal observations in l_clk.
    input wire dac_take,
    input wire elapsed_src,
    input wire format_src,
    input wire [31:0] abs_now32_src,
    input wire snapshot_valid,
    input wire current_bank,
    input wire snapshot_empty,
    input wire rx_lmac_expected_nesn_src,
    input wire [1:0] rx_reply_prepared_queue,
    input wire [15:0] snapshot_frame,
    input wire rx_reply_commit_src,
    input wire [15:0] reply_tag_src,
    input wire [1:0] rx_observation_valid_src,
    input wire [71:0] observation0_src,
    input wire [71:0] observation1_src,
    input wire [10:0] rx_observation_length0_src,
    input wire [10:0] rx_observation_length1_src,
    input wire [31:0] rx_slot_generation0_src,
    input wire [31:0] rx_slot_generation1_src,
    input wire [175:0] rx_lmac_state_src,
    input wire secure_src,
    input wire rx_lmac_ack_valid_src,
    input wire [79:0] rx_lmac_counters_src,
    input wire [15:0] ack_tag_src,
    input wire [31:0] first_take32,
    input wire [31:0] last_take32,
    // CPU launch and receipt fields. Slot 0 occupies the low bits of each pair.
    output reg [19:0] launch_bundle,
    (* keep = "true" *) output reg [31:0] prepared_at,
    output reg was_prepared,
    output reg was_taken,
    output reg was_fired,
    output reg [3:0] status,
    output reg [5:0] reason,
    output wire event_formatted,
    (* keep = "true" *) output reg [1:0] final_valid_cpu,
    (* keep = "true" *) output reg [143:0] final_obs_cpu,
    (* keep = "true" *) output reg [21:0] final_len_cpu,
    (* keep = "true" *) output reg [63:0] final_gen_cpu,
    (* keep = "true" *) output reg [63:0] final_link_seq_cpu,
    (* keep = "true" *) output reg [3:0] final_link_bits_cpu,
    (* keep = "true" *) output reg final_link_cpu,
    (* keep = "true" *) output reg final_ack_cpu,
    (* keep = "true" *) output reg final_secure_cpu,
    (* keep = "true" *) output reg final_plain_duplicate_cpu,
    (* keep = "true" *) output reg [79:0] final_counters_cpu,
    (* keep = "true" *) output reg [15:0] final_ack_tag_cpu,
    (* keep = "true" *) output reg [15:0] selected_reply_id_cpu,
    (* keep = "true" *) output reg [31:0] final_first_take_cpu,
    (* keep = "true" *) output reg [31:0] final_last_take_cpu
);
  // Launch choice and timestamp are sampled together after reservation readiness.
  reg launch_request, launch_ack;
  (* ASYNC_REG="TRUE" *) reg [1:0] launch_sync, launch_return, elapsed_sync, format_sync;
  reg [19:0] launch_source;
  reg [31:0] prepare_source;
  reg elapsed_source, format_toggle;
  reg format_captured;
  (* keep = "true" *) reg final_take_cpu;
  reg [15:0] selected_reply_id;
  reg [1:0] final_valid;
  reg take_since_arm, final_take;
  reg [71:0] final_obs[0:1];
  reg [10:0] final_len[0:1];
  reg [31:0] final_gen[0:1];
  reg [63:0] final_link_seq;
  reg [3:0] final_link_bits;
  reg final_link, final_ack;
  reg final_secure, final_plain_duplicate;
  reg [79:0] final_counters;
  reg [15:0] final_ack_tag;
  always @(posedge l_clk or negedge source_resetn)
    if (!source_resetn) begin
      launch_sync <= 0;
      launch_ack <= 0;
      format_toggle <= 0;
    end else begin
      launch_sync <= {launch_sync[0], launch_request};
      if (launch_ack != launch_sync[1]) launch_ack <= launch_sync[1];
      if (format_src) format_toggle <= !format_toggle;
    end

  always @(posedge l_clk)
    if (!source_resetn) begin
      take_since_arm <= 0;
      elapsed_source <= 0;
    end else begin
      if (dac_take) take_since_arm <= 1;
      else if (launch_ack != launch_sync[1]) take_since_arm <= 0;
      elapsed_source <= elapsed_src;
    end

  always @(posedge l_clk) begin
    if (launch_ack != launch_sync[1]) begin
      prepare_source <= abs_now32_src;
      launch_source <= {
        snapshot_valid,
        current_bank,
        snapshot_empty,
        rx_lmac_expected_nesn_src ^ rx_reply_prepared_queue[current_bank],
        snapshot_frame
      };
    end
    if (launch_ack != launch_sync[1]) selected_reply_id <= 0;
    if (rx_reply_commit_src) selected_reply_id <= reply_tag_src;
    if (format_src) begin
      final_take <= take_since_arm;
      final_valid <= rx_observation_valid_src;
      final_obs[0] <= observation0_src;
      final_obs[1] <= observation1_src;
      final_len[0] <= rx_observation_length0_src;
      final_len[1] <= rx_observation_length1_src;
      final_gen[0] <= rx_slot_generation0_src;
      final_gen[1] <= rx_slot_generation1_src;
      final_link_seq <= rx_lmac_state_src[95:32];
      final_link_bits <= rx_lmac_state_src[3:0];
      final_link <= rx_lmac_state_src[8];
      final_secure <= SECURITY_ENABLED && secure_src;
      final_plain_duplicate <= rx_lmac_state_src[10];
      final_counters <= SECURITY_ENABLED && secure_src ?
          rx_lmac_state_src[175:96] : rx_lmac_counters_src;
      final_ack <= rx_lmac_ack_valid_src;
      final_ack_tag <= ack_tag_src;
    end
  end
  always @(posedge s_axi_aclk or negedge s_axi_aresetn)
    if (!s_axi_aresetn) begin
      launch_return <= 0;
      elapsed_sync  <= 0;
      format_sync   <= 0;
    end else begin
      launch_return <= {launch_return[0], launch_ack};
      elapsed_sync  <= {elapsed_sync[0], elapsed_source};
      format_sync   <= {format_sync[0], format_toggle};
    end

  // Replicate the local enable, never a synchronizer stage.
  (* max_fanout = 64 *) wire capture_format = format_sync[1] != format_captured;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) format_captured <= 0;
    else if (capture_format) begin
      format_captured <= format_sync[1];
      final_valid_cpu <= final_valid;
      final_take_cpu <= final_take;
      final_obs_cpu <= {final_obs[1], final_obs[0]};
      final_len_cpu <= {final_len[1], final_len[0]};
      // EVENT admission requires all old RX slots retired. The captured
      // generation can serve slot commands directly once its receipts publish.
      final_gen_cpu <= {final_gen[1], final_gen[0]};
      {final_link_cpu, final_link_bits_cpu, final_link_seq_cpu} <= {
        final_link, final_link_bits, final_link_seq
      };
      {final_ack_cpu, final_ack_tag_cpu, final_secure_cpu, final_plain_duplicate_cpu} <= {
        final_ack, final_ack_tag, final_secure, final_plain_duplicate
      };
      final_counters_cpu <= final_counters;
      selected_reply_id_cpu <= selected_reply_id;
      {final_first_take_cpu, final_last_take_cpu} <= {first_take32, last_take32};
    end
  end

  localparam EV_IDLE=0,EV_RESERVE=1,EV_SNAPSHOT=2,EV_FIRE=3,EV_RUN=4,
    EV_LISTEN=5,EV_DRAIN=6,EV_FORMAT=7,EV_CHECK_PREPARE=8;
  reg [3:0] execution;
  reg format_seen, cancelled;
  assign first_prepared = execution == EV_CHECK_PREPARE && !preparation_late;
  assign result_fault=result_valid && !fire_cpu && execution==EV_RUN &&
    (result_code==8 || result_code==16 || result_code==38);
  assign event_formatted = execution == EV_FORMAT && format_captured != format_seen && coord_idle;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      execution <= EV_IDLE;
      coord_start <= 0;
      coord_close <= 0;
      fire_cpu <= 0;
      permit_cpu <= 0;
      cancel_tx <= 0;
      launch_request <= 0;
      format_seen <= 0;
      was_fired <= 0;
      status <= 0;
      reason <= 0;
      was_prepared <= 0;
      was_taken <= 0;
      cancelled <= 0;
    end else begin
      coord_start <= 0;
      coord_close <= 0;
      fire_cpu <= 0;
      case (execution)
        EV_IDLE:
        if (start_event) begin
          coord_start <= 1;
          execution <= EV_RESERVE;
          cancel_tx <= 0;
          status <= 0;
          reason <= 0;
          was_prepared <= 0;
          was_taken <= 0;
          was_fired <= 0;
          cancelled <= 0;
        end
        EV_RESERVE:
        if (coord_ready || (action == 4 && coord_failed)) begin
          launch_request <= !launch_request;
          execution <= EV_SNAPSHOT;
        end else if (coord_failed) begin
          status <= 5;
          reason <= 18;
          execution <= EV_DRAIN;
        end
        EV_SNAPSHOT:
        if (launch_request == launch_return[1]) begin
          launch_bundle <= launch_source;
          prepared_at <= prepare_source;
          was_prepared <= 1;
          execution <= EV_CHECK_PREPARE;
        end
        EV_CHECK_PREPARE: begin
          if (preparation_late) begin
            status <= 5;
            reason <= 8;
            execution <= EV_DRAIN;
          end else execution <= action == 3 ? EV_LISTEN : EV_FIRE;
        end
        EV_FIRE: begin
          permit_cpu <= 1;
          fire_cpu   <= 1;
          was_fired  <= 1;
          execution  <= EV_RUN;
        end
        EV_RUN:
        if (result_valid && !fire_cpu) begin
          was_taken <= taken;
          permit_cpu <= 0;
          status <= result_code == 0 ? 0 : result_code == 8 ? 4 : 5;
          reason<=result_code==0 ? 0 : result_code==9 ? 8 :
            result_code==7 ? 22 : result_code==16 ? 24 :
            result_code==35 ? 25 : result_code==36 ? 10 :
            result_code==38 ? 24 : result_code==39 ? 8 : 6;
          // Long FT2 self frames exceed the RX history limit. Once the
          // complete reply has crossed the DAC and RX admission has ended,
          // drain the old groups without waiting out unused peer airtime.
          // Empty replies still need the normal calibration observation.
          execution <= result_code == 0 && action != 4 &&
              !(action == 2 && taken && completed_long_reply) ? EV_LISTEN : EV_DRAIN;
        end
        EV_LISTEN: if (elapsed_sync[1]) execution <= EV_DRAIN;
        EV_DRAIN:
        if (tx_quiet) begin
          coord_close <= 1;
          execution   <= EV_FORMAT;
          cancel_tx   <= 0;
          if (cancelled && was_fired) begin
            was_taken <= taken;
            status <= taken ? 3 : 2;
          end
        end
        EV_FORMAT:
        if (event_formatted) begin
          if (cancelled) begin
            was_taken <= was_fired && final_take_cpu;
            status <= was_fired && final_take_cpu ? 3 : 2;
            reason <= freeze ? 21 : was_fired && final_take_cpu ? 20 : 19;
          end
          format_seen <= format_captured;
          execution   <= EV_IDLE;
        end
      endcase
      if(execution!=EV_IDLE && execution!=EV_DRAIN && execution!=EV_FORMAT &&
        (cancel_event || freeze || abort_event || instant_block_cpu)) begin
        cancel_tx <= 1;
        permit_cpu <= 0;
        fire_cpu <= 0;
        execution <= EV_DRAIN;
        cancelled <= !abort_event;
        status <= abort_event ? 4 : 2;
        reason <= abort_event ? (clock_fault_cpu ? 22 : 24) : freeze ? 21 : 19;
      end
    end
  end
endmodule
