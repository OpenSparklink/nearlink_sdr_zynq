// SPDX-License-Identifier: AGPL-3.0-only
`timescale 1ns / 1ps

// One link-scoped reservation. AXI owns the descriptor and the receipt. The
// sample clock owns the decision to start reconfiguration and the deadline.
module sle_io_phy_instant (
    input wire cpu_clk,
    cpu_resetn,
    source_clk,
    source_resetn,
    input wire write,
    input wire [4:0] write_word,
    read_word,
    input wire [31:0] write_data,
    output reg [31:0] read_data,
    input wire arm_allowed_cpu,
    stop_cpu,
    clear_scope_cpu,
    input wire [2:0] active_slot_cpu,
    input wire [31:0] bound_phy_cpu,
    input wire tx_ready_cpu,
    ingress_idle_cpu,
    first_prepared_cpu,
    output wire pending_cpu,
    lock_slots_cpu,
    ingress_fenced_cpu,
    block_cpu,
    output wire irq_event_cpu,
    output wire [7:0] failed_slots_cpu,
    output wire [31:0] cutoff_cpu,
    active_phy_cpu,
    output reg first_event_cpu,
    output reg [63:0] first_start_cpu,
    output reg [31:0] first_apply_cpu,
    output wire change_cpu,
    output wire [1:0] target_cpu,
    input wire [63:0] now_src,
    input wire clock_valid_src,
    old_rx_legal_src,
    rx_ready_src,
    tx_ready_src,
    drained_src,
    input wire [2:0] active_slot_src,
    input wire [2:0] next_slot_src,
    input wire external_fence_src,
    (* KEEP = "TRUE" *) output reg fence_src,
    block_src,
    output wire change_src,
    output wire [1:0] target_src
);
  localparam [2:0] IDLE = 0, PENDING = 1, APPLIED = 2, REJECTED = 3, EXPIRED = 4, CANCELED = 5;
  localparam [1:0] SRC_IDLE = 0, SRC_CHECK = 1, SRC_WAIT = 2, SRC_READY = 3;
  localparam [1:0] DONE_APPLIED = 0, DONE_CANCELED = 1, DONE_EXPIRED = 2, DONE_PARTIAL = 3;
  localparam [63:0] FENCE_LEAD = 64'd32, SETTLE_TIME = 64'd256;

  reg [4:0] config_shadow;
  reg config_valid;
  reg [31:0] gen_shadow;
  reg [63:0] id_shadow, apply_shadow, event_shadow;
  reg [31:0] receipt_gen, last_gen_cpu;
  reg receipt_scope_valid;
  reg [63:0] receipt_id, receipt_event;
  reg [2:0] status_cpu;
  reg arm_staged, arm_static_ok;
  reg [1:0] previous_phy_cpu, home_phy_cpu;
  reg changed_cpu, failed_cpu, partial_cpu;
  reg [2:0] slot_cpu;
  reg request_cpu, cancel_cpu, install_ack_cpu;
  // Both request levels enter the synchronizers directly from CPU flops.
  // Stretch STOP across the entire outstanding request, including ARM.
  (* KEEP = "TRUE" *) reg stop_latched_cpu, clear_request_cpu;
  reg gate_ack_cpu, gate_hold_cpu;
  (* ASYNC_REG = "TRUE" *) reg [1:0] gate_sync_cpu, gate_ack_sync_src;
  reg gate_req_src, gate_sent_src;
  reg tx_wait_cpu;
  (* KEEP = "TRUE" *) reg [63:0] apply_cpu;
  wire [63:0] receipt_actual = status_cpu == APPLIED ? apply_cpu : 64'd0;
  (* KEEP = "TRUE" *) reg [4:0] config_cpu;
  (* ASYNC_REG = "TRUE" *) reg [1:0] done_sync_cpu, install_sync_cpu, block_sync_cpu;

  reg [1:0] phase_src;
  reg seen_src, done_src, install_src;
  (* KEEP = "TRUE" *) reg [1:0] result_src, result_cpu;
  (* KEEP = "TRUE" *) reg [63:0] apply_src;
  (* KEEP = "TRUE" *) reg [4:0] config_src;
  reg failed_src;
  (* ASYNC_REG = "TRUE" *) reg [1:0]
      request_sync_src, cancel_sync_src, stop_sync_src, clear_sync_src, install_ack_sync_src;

  function [31:0] profile_word(input [1:0] profile);
    profile_word = profile[0] ? (profile[1] ? 32'h204 : 32'h104) : 32'h003;
  endfunction
  function supported_profile(input [31:0] profile);
    supported_profile = profile == 32'h003 || profile == 32'h104 || profile == 32'h204;
  endfunction

  wire [1:0] previous_profile = {bound_phy_cpu[9], bound_phy_cpu[2]};
  wire [64:0] advance = {1'b0, event_shadow} - {1'b0, apply_shadow};
  wire matching_receipt = receipt_gen == gen_shadow && receipt_id == id_shadow;
  wire capture_arm = write && write_word == 2 && write_data == 1 && !pending_cpu &&
      !(matching_receipt && receipt_scope_valid);
  wire legal_descriptor = config_valid && gen_shadow > last_gen_cpu &&
      id_shadow != 0 && apply_shadow >= FENCE_LEAD &&
      advance[64:31] == 0 && advance[30:8] != 0;
  wire arm_permitted = arm_allowed_cpu && !stop_cpu && !clear_scope_cpu && !failed_cpu &&
      !first_event_cpu && supported_profile(
      bound_phy_cpu
  ) && gate_sync_cpu[1] == gate_ack_cpu && !gate_hold_cpu;
  wire commit_arm = arm_staged && arm_static_ok && arm_permitted &&
      slot_cpu == active_slot_cpu && previous_phy_cpu == previous_profile &&
      target_cpu[0] != previous_profile[0];
  reg result_captured_cpu;
  wire capture_result = pending_cpu && !arm_staged && done_sync_cpu[1] == request_cpu;
  wire complete_cpu = capture_result && result_captured_cpu;
  always @(posedge cpu_clk) begin
    result_captured_cpu <= cpu_resetn && capture_result;
    if (capture_result) result_cpu <= result_src;
  end
  assign irq_event_cpu = capture_arm || (arm_staged && !commit_arm) || complete_cpu;
  assign pending_cpu = status_cpu == PENDING;
  assign lock_slots_cpu = pending_cpu || changed_cpu || partial_cpu || first_event_cpu;
  assign failed_slots_cpu = failed_cpu ? 8'b1 << slot_cpu : 8'd0;
  assign block_cpu = failed_slots_cpu[active_slot_cpu] || (pending_cpu && block_sync_cpu[1]);
  assign ingress_fenced_cpu = pending_cpu && (gate_hold_cpu || gate_sync_cpu[1] != gate_ack_cpu);
  assign cutoff_cpu = apply_cpu[31:0] - FENCE_LEAD[31:0];
  assign active_phy_cpu = partial_cpu ? 32'd0 : pending_cpu ? profile_word(
      previous_phy_cpu
  ) : bound_phy_cpu;
  assign change_cpu = pending_cpu && !arm_staged && !stop_cpu &&
      install_sync_cpu[1] != install_ack_cpu && !tx_wait_cpu;
  assign target_cpu = config_cpu[1:0];

  always @* begin
    read_data = 0;
    case (read_word)
      0: read_data = 32'h00010000;
      1: read_data = {29'd0, status_cpu};
      // Words 2 through 10 are write-only. Read the captured receipt below.
      11: read_data = receipt_gen;
      12: read_data = receipt_id[31:0];
      13: read_data = receipt_id[63:32];
      14: read_data = receipt_actual[31:0];
      15: read_data = receipt_actual[63:32];
      16: read_data = receipt_event[31:0];
      17: read_data = receipt_event[63:32];
      18: read_data = active_phy_cpu;
      default: read_data = 0;
    endcase
  end

  // All receipt fields are held while the command is pending, then terminal
  // until a different ARM is submitted.
  always @(posedge cpu_clk) begin
    if (!cpu_resetn) begin
      request_cpu <= 0;
      cancel_cpu <= 0;
      stop_latched_cpu <= 0;
      clear_request_cpu <= 1;
      gate_sync_cpu <= 0;
      gate_ack_cpu <= 0;
      gate_hold_cpu <= 0;
      config_shadow <= 0;
      config_valid <= 0;
      gen_shadow <= 0;
      id_shadow <= 0;
      apply_shadow <= 0;
      event_shadow <= 0;
      receipt_gen <= 0;
      last_gen_cpu <= 0;
      receipt_scope_valid <= 0;
      receipt_id <= 0;
      receipt_event <= 0;
      status_cpu <= IDLE;
      arm_staged <= 0;
      arm_static_ok <= 0;
      previous_phy_cpu <= 0;
      home_phy_cpu <= 0;
      changed_cpu <= 0;
      failed_cpu <= 0;
      partial_cpu <= 0;
      slot_cpu <= 0;
      first_event_cpu <= 0;
      first_start_cpu <= 0;
      first_apply_cpu <= 0;
      apply_cpu <= 0;
      config_cpu <= 0;
      install_ack_cpu <= 0;
      tx_wait_cpu <= 0;
      done_sync_cpu <= 0;
      install_sync_cpu <= 0;
      block_sync_cpu <= 0;
    end else begin
      gate_sync_cpu <= {gate_sync_cpu[0], gate_req_src};
      if (!pending_cpu) gate_hold_cpu <= 0;
      if (gate_sync_cpu[1] != gate_ack_cpu && (!pending_cpu || ingress_idle_cpu)) begin
        gate_ack_cpu  <= gate_sync_cpu[1];
        gate_hold_cpu <= pending_cpu;
      end
      done_sync_cpu <= {done_sync_cpu[0], done_src};
      install_sync_cpu <= {install_sync_cpu[0], install_src};
      block_sync_cpu <= {block_sync_cpu[0], block_src};
      if (first_prepared_cpu || clear_scope_cpu) first_event_cpu <= 0;
      if (clear_scope_cpu) begin
        last_gen_cpu <= 0;
        receipt_scope_valid <= 0;
        changed_cpu <= 0;
        failed_cpu <= 0;
        partial_cpu <= 0;
      end
      clear_request_cpu <= clear_scope_cpu;
      stop_latched_cpu  <= stop_cpu || (pending_cpu && stop_latched_cpu);
      if (change_cpu) tx_wait_cpu <= 1;
      if ((tx_wait_cpu && tx_ready_cpu) || (!pending_cpu || stop_cpu)) begin
        install_ack_cpu <= install_sync_cpu[1];
        tx_wait_cpu <= 0;
      end
      if (complete_cpu) begin
        cancel_cpu <= 0;
        case (result_cpu)
          DONE_APPLIED: begin
            status_cpu <= APPLIED;
            if (!stop_cpu && !clear_scope_cpu) begin
              changed_cpu <= target_cpu != home_phy_cpu;
              first_event_cpu <= 1;
              // A rejected ARM can overwrite the receipt before this event is prepared.
              first_start_cpu <= receipt_event;
              first_apply_cpu <= apply_cpu[31:0];
            end
          end
          DONE_CANCELED: status_cpu <= CANCELED;
          default: begin
            status_cpu <= EXPIRED;
            if (!clear_scope_cpu) begin
              failed_cpu  <= 1;
              partial_cpu <= result_cpu == DONE_PARTIAL;
            end
          end
        endcase
      end
      // The mailbox words load on ARM. Only the next edge can issue them,
      // after the range checks settle and live admission is checked again.
      arm_staged <= capture_arm;
      if (capture_arm) begin
        arm_static_ok <= legal_descriptor && arm_permitted && config_shadow[4:2] == active_slot_cpu;
        receipt_scope_valid <= !clear_scope_cpu;
        receipt_gen <= gen_shadow;
        receipt_id <= id_shadow;
        receipt_event <= event_shadow;
        status_cpu <= PENDING;
        apply_cpu <= apply_shadow;
        config_cpu <= config_shadow;
        if (!failed_cpu) slot_cpu <= config_shadow[4:2];
        previous_phy_cpu <= previous_profile;
      end
      if (commit_arm) begin
        last_gen_cpu <= receipt_gen;
        request_cpu  <= !request_cpu;
        if (!changed_cpu) home_phy_cpu <= previous_phy_cpu;
      end else if (arm_staged) status_cpu <= REJECTED;
      if (write) begin
        case (write_word)
          2: begin
            if (write_data == 2 && pending_cpu && (!arm_staged || commit_arm) && matching_receipt)
              cancel_cpu <= 1;
          end
          3: begin
            config_valid  <= write_data[31:19] == 0 && supported_profile({16'd0, write_data[15:0]});
            config_shadow <= {write_data[18:16], write_data[9], write_data[2]};
          end
          4: gen_shadow <= write_data;
          5: id_shadow[31:0] <= write_data;
          6: id_shadow[63:32] <= write_data;
          7: apply_shadow[31:0] <= write_data;
          8: apply_shadow[63:32] <= write_data;
          9: event_shadow[31:0] <= write_data;
          10: event_shadow[63:32] <= write_data;
          default: ;
        endcase
      end
    end
  end

  // ARM rejects apply times below FENCE_LEAD. Share one subtraction for
  // the fence, admission horizon and expiry. Keep the borrow on late samples.
  wire [64:0] remaining_src = {1'b0, apply_src} - {1'b0, now_src};
  wire passed_src = remaining_src[64];
  wire beyond_horizon_src = |remaining_src[63:31];
  wire at_fence_src = passed_src ||
      (!beyond_horizon_src && remaining_src[30:0] <= FENCE_LEAD[30:0]);
  wire at_apply_src = apply_src == now_src;
  wire slot_matches_src = config_src[4:2] == active_slot_src;
  wire due_src = phase_src == SRC_WAIT && at_apply_src;
  wire software_cancel_src = cancel_sync_src[1] && !passed_src && !at_apply_src;
  wire cancel_requested_src = stop_sync_src[1] || clear_sync_src[1];
  assign target_src = config_src[1:0];
  // The monitored RX clock has two edges per sample. At the second
  // edge the LSB is unchanged, so the pending increment will reach
  // the next sample. Predecode both thresholds for the registered
  // fences. The actual reconfiguration still requires exact equality.
  reg  prior_lsb_src;
  wire advancing_src = now_src[0] == prior_lsb_src;
  wire fence_next_src = at_fence_src || (advancing_src && remaining_src == FENCE_LEAD + 1);
  wire apply_next_src = at_apply_src || (advancing_src && remaining_src == 1);
  assign change_src = due_src && clock_valid_src && slot_matches_src &&
      old_rx_legal_src && drained_src && !cancel_requested_src &&
      gate_sent_src && gate_ack_sync_src[1] == gate_req_src;

  // Use the same terminal decision for the receipt and both registered
  // outputs. Cancellation (including the last edge before apply) must
  // neither emit a block pulse nor prolong the fence for an extra edge.
  wire canceled_src = cancel_requested_src || (phase_src != SRC_READY && software_cancel_src);
  wire expired_src = !clock_valid_src || !slot_matches_src ||
      (phase_src == SRC_CHECK && (at_fence_src || beyond_horizon_src)) ||
      (phase_src == SRC_WAIT && ((due_src && !change_src) || passed_src)) ||
      (phase_src == SRC_READY && remaining_src[31:0] == -SETTLE_TIME[31:0]);
  wire settled_src = phase_src == SRC_READY && rx_ready_src && tx_ready_src &&
      install_ack_sync_src[1] == install_src;
  wire terminal_src = phase_src != SRC_IDLE && (canceled_src || expired_src || settled_src);
  wire failed_next_src = (failed_src && !clear_sync_src[1]) ||
      (terminal_src && !canceled_src && expired_src);
  wire ready_next_src = change_src || (phase_src == SRC_READY && !terminal_src);
  wire waiting_next_src = (phase_src == SRC_CHECK || phase_src == SRC_WAIT) &&
      !terminal_src && !change_src;

  always @(posedge source_clk) begin
    if (!source_resetn) begin
      fence_src <= 0;
      block_src <= 0;
      prior_lsb_src <= 0;
      gate_req_src <= 0;
      gate_sent_src <= 0;
      gate_ack_sync_src <= 0;
      request_sync_src <= 0;
      cancel_sync_src <= 0;
      stop_sync_src <= 0;
      clear_sync_src <= 0;
      install_ack_sync_src <= 0;
      phase_src <= SRC_IDLE;
      seen_src <= 0;
      done_src <= 0;
      install_src <= 0;
      result_src <= DONE_CANCELED;
      apply_src <= 0;
      config_src <= 0;
      failed_src <= 0;
    end else begin
      gate_ack_sync_src <= {gate_ack_sync_src[0], gate_ack_cpu};
      if (phase_src == SRC_IDLE) gate_sent_src <= 0;
      else if (fence_src && !gate_sent_src && gate_ack_sync_src[1] == gate_req_src) begin
        gate_req_src  <= !gate_req_src;
        gate_sent_src <= 1;
      end
      request_sync_src <= {request_sync_src[0], request_cpu};
      cancel_sync_src <= {cancel_sync_src[0], cancel_cpu};
      stop_sync_src <= {stop_sync_src[0], stop_latched_cpu};
      clear_sync_src <= {clear_sync_src[0], clear_request_cpu};
      install_ack_sync_src <= {install_ack_sync_src[0], install_ack_cpu};
      prior_lsb_src <= now_src[0];
      failed_src <= failed_next_src;
      fence_src <= external_fence_src || (waiting_next_src && fence_next_src) || ready_next_src;
      // An expired slot may switch away. Qualify the registered block
      // with the identity that will be live after this edge.
      block_src <= ((waiting_next_src && apply_next_src) || ready_next_src || failed_next_src) &&
          config_src[4:2] == next_slot_src;
      if (phase_src == SRC_IDLE) begin
        if (request_sync_src[1] != seen_src) begin
          seen_src   <= request_sync_src[1];
          apply_src  <= apply_cpu;
          config_src <= config_cpu;
          phase_src  <= SRC_CHECK;
        end
      end else if (terminal_src) begin
        result_src <= canceled_src ? DONE_CANCELED : !expired_src ? DONE_APPLIED :
            phase_src == SRC_READY ? DONE_PARTIAL : DONE_EXPIRED;
        done_src <= seen_src;
        phase_src <= SRC_IDLE;
      end else if (change_src) begin
        install_src <= !install_src;
        phase_src   <= SRC_READY;
      end else if (phase_src == SRC_CHECK) phase_src <= SRC_WAIT;
    end
  end
endmodule
