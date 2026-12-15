// SPDX-License-Identifier: AGPL-3.0-only
// One accepted mode-3 EVENT. Queue-facing ports are exclusively l_clk-local.
// start_cpu is a pulse AFTER relative conversion and span validation. The
// caller's registered window_*_cpu bundle must remain held through idle_cpu;
// last is inclusive (the executor's existing conversion), installed close is
// half-open. Full EVENT identity stays in the CPU owner, never in the token.
// The CPU converter bounds end - captured NOW to <2^31-2^17 samples, and
// open >= origin; EVENT admission already orders NOW < open < close < end.
// The spare 2^17 covers <66000-sample frames plus bounded copy/CDC drain.
// groups_drained_src certifies ALL old parser, failure and copier groups drained
// with input admission closed, not just empty retained banks. Admitted tags
// are fresh after that fence; never re-tag old groups. Hold it until enable_src
// and close new admission when enable_src falls at EVENT end. Delayed groups
// keep their original tags and must drain within the stated 2^17 margin.
// start_cpu to readiness consumed by the executor is <= 5 CPU + 8 l_clk
// periods, including two full settling edges after install. At 100/61.44 MHz
// and 4 MSps this is <1 sample; the extra four CPU span-check edges keep the
// added wait <1 sample against SLE_PL_IO_EVENT_GUARD=6000. No PREP/reply work is
// included in this bound. Clock failure recovery belongs to the owner.
// Phase 6 STOP FREEZE: freeze_cpu is a registered level held until the
// binding ends, crossing as its own req/ACK pair (freeze_req_sync_src ->
// freeze_src -> frozen_ack_sync_cpu). The l_clk edge that registers
// freeze_src also clears enable_src, so parser admission and the queue cut
// change on ONE source edge (the FREEZE edge). stop_mb_flags_cpu is held
// with the request and captured only after both synchronizer stages.
// drain_src is a registered level (frozen, groups drained, idle, no request)
// with its own two-flop synchronizer; it is monotonic once STOP blocks new
// reservations. Neither ack says the retained banks are empty.
module sle_io_coordinator #(
    parameter RX_LMAC = 0,
    parameter PHY_READY_FENCE = 0,
    parameter ASYNC_RESERVATION = 0,
    parameter ACK_RETIRE = ASYNC_RESERVATION,
    parameter FINAL_OBSERVATION = 0
) (
    input wire cpu_clk,
    cpu_resetn,
    input wire start_cpu,
    close_cpu,
    input wire event_valid_cpu,
    input wire [1:0] event_mask_cpu,
    input wire [31:0] window_open_cpu,
    window_last_cpu,
    input wire [63:0] event_end_cpu,
    output reg [63:0] event_end_src,
    input wire [6:0] event_seed_cpu,
    output reg [6:0] event_seed_src,
    output wire idle_cpu,
    output reg ready_cpu,
    failed_cpu,
    finished_cpu,
    input wire l_clk,
    source_resetn,
    output wire capture_event_src,
    input wire phy_ready_src,
    input wire groups_drained_src,
    binding_fence_src,
    lmac_enabled_src,
    lmac_ready_src,
    output reg reserve_request,
    output reg [3:0] reserve_token,
    output reg [1:0] reserve_mask,
    input wire reserve_ready,
    reserve_done,
    input wire retire_ready,
    retire_done,
    input wire [1:0] retire_code,
    output reg retire_error_src,
    output reg observation_request,
    input wire observation_ready,
    observation_done,
    observation_error,
    input wire [1:0] final_observation_valid,
    input wire [3:0] credit_token,
    input wire [1:0] credit_mask,
    reservation_ok,
    observation_valid,
    output reg [3:0] observation_token,
    output reg [31:0] observation_window_open,
    observation_window_close,
    output reg [1:0] observation_retire,
    output reg enable_src,
    // Registered attachment only; the next task supplies the RESULT formatter.
    output reg format_trigger,
    input wire freeze_cpu,
    stop_mb_flags_cpu,
    output wire frozen_cpu,
    drained_cpu,
    output reg freeze_src,
    output wire keep_window_src,
    binding_idle_src
);
  (* ASYNC_REG = "TRUE" *) reg [1:0] freeze_req_sync_src, frozen_ack_sync_cpu, drained_ack_sync_cpu;
  reg drain_src, stop_cmd_flags_src, lmac_frozen_src;
  wire freeze_ack_src = RX_LMAC ? lmac_frozen_src : freeze_src;
  assign frozen_cpu = frozen_ack_sync_cpu[1];
  assign drained_cpu = drained_ack_sync_cpu[1];
  assign keep_window_src = stop_cmd_flags_src;
  reg request_cpu;
  reg [31:0] window_close_cpu;
  reg [2:0] mb_flags_cpu, cmd_flags_src;
  (* ASYNC_REG = "TRUE" *) reg [1:0] req_sync_src, end_req_sync_src, ack_sync_cpu;
  reg ack_src, result_src, pending_cpu, close_pending;
  assign idle_cpu = !pending_cpu && !ack_sync_cpu[1];
  always @(posedge cpu_clk or negedge cpu_resetn) begin
    if (!cpu_resetn) begin
      request_cpu <= 0;
      mb_flags_cpu <= 0;
      ack_sync_cpu <= 0;
      frozen_ack_sync_cpu <= 0;
      drained_ack_sync_cpu <= 0;
      pending_cpu <= 0;
      close_pending <= 0;
      ready_cpu <= 0;
      failed_cpu <= 0;
      finished_cpu <= 0;
    end else begin
      ack_sync_cpu <= {ack_sync_cpu[0], ack_src};
      frozen_ack_sync_cpu <= {frozen_ack_sync_cpu[0], freeze_ack_src};
      drained_ack_sync_cpu <= {drained_ack_sync_cpu[0], drain_src};
      finished_cpu <= 0;
      if (start_cpu && idle_cpu) begin
        request_cpu <= 1;
        mb_flags_cpu <= {event_valid_cpu, event_mask_cpu};
        window_close_cpu <= window_last_cpu + 1'b1;
        pending_cpu <= 1;
        close_pending <= 0;
        ready_cpu <= 0;
        failed_cpu <= 0;
      end
      // Result is held before ACK traverses both synchronizer edges.
      if (pending_cpu && request_cpu && ack_sync_cpu[1]) begin
        ready_cpu  <= result_src;
        failed_cpu <= !result_src;
      end
      if (close_cpu) close_pending <= 1;
      if (pending_cpu && ack_sync_cpu[1] && (close_cpu || close_pending)) begin
        request_cpu <= 0;
        ready_cpu   <= 0;
      end
      if (pending_cpu && !request_cpu && !ack_sync_cpu[1]) begin
        pending_cpu  <= 0;
        finished_cpu <= 1;
        failed_cpu   <= 0;
      end
    end
  end
  localparam [3:0] IDLE=0, GRANT=1, SETTLE1=2, SETTLE2=3,
        ACTIVE=4, DRAIN=5, RETIRE=6, REQUEST=7, OBSERVE=8, DISPOSE=9;
  reg [3:0] state;
  assign capture_event_src = state == IDLE && req_sync_src[1];
  assign binding_idle_src = state == IDLE && !req_sync_src[1] && !reserve_request && !enable_src;
  reg [1:0] grant_age, owned_mask;
  reg retire_pending;
  reg [1:0] final_mask;
  wire receiver_ready = !PHY_READY_FENCE || phy_ready_src;
  always @(posedge l_clk or negedge source_resetn) begin
    if (!source_resetn) begin
      req_sync_src <= 0;
      end_req_sync_src <= 0;
      freeze_req_sync_src <= 0;
      freeze_src <= 0;
      drain_src <= 0;
      lmac_frozen_src <= 0;
      stop_cmd_flags_src <= 0;
      cmd_flags_src <= 0;
      state <= IDLE;
      ack_src <= 0;
      result_src <= 0;
      reserve_request <= 0;
      reserve_token <= 0;
      reserve_mask <= 0;
      observation_token <= 0;
      observation_window_open <= 0;
      observation_window_close <= 0;
      observation_retire <= 0;
      enable_src <= 0;
      format_trigger <= 0;
      observation_request <= 0;
      owned_mask <= 0;
      retire_pending <= 0;
      retire_error_src <= 0;
      final_mask <= 0;
      grant_age <= 0;
      event_end_src <= 0;
      event_seed_src <= 0;
    end else begin
      req_sync_src <= {req_sync_src[0], request_cpu};
      end_req_sync_src <= {end_req_sync_src[0], close_pending};
      freeze_req_sync_src <= {freeze_req_sync_src[0], freeze_cpu};
      freeze_src <= freeze_req_sync_src[1];
      if (freeze_req_sync_src[1] && !freeze_src) stop_cmd_flags_src <= stop_mb_flags_cpu;
      if (!freeze_req_sync_src[1]) stop_cmd_flags_src <= 0;
      lmac_frozen_src <= freeze_src && (!lmac_enabled_src || !lmac_ready_src);
      drain_src <= freeze_ack_src && groups_drained_src && state == IDLE && !req_sync_src[1];
      reserve_request <= 0;
      observation_retire <= 0;
      format_trigger <= 0;
      observation_request <= 0;
      case (state)
        IDLE:
        if (capture_event_src) begin
          cmd_flags_src <= mb_flags_cpu;
          event_end_src <= event_end_cpu;
          event_seed_src <= event_seed_cpu;
          state <= REQUEST;
        end
        REQUEST: begin
          owned_mask <= 0;
          result_src <= 0;
          retire_error_src <= 0;
          if (!binding_fence_src && cmd_flags_src[2] && cmd_flags_src[0] && groups_drained_src && reserve_ready) begin
            reserve_token <= reserve_token + 1'b1;
            reserve_mask <= cmd_flags_src[1:0];
            reserve_request <= 1;
            if (ASYNC_RESERVATION) begin
              // The bridge installs context before returning the
              // grant. Hold it through late-grant/close retirement.
              observation_token <= reserve_token + 1'b1;
              observation_window_open <= window_open_cpu;
              observation_window_close <= window_close_cpu;
            end
            grant_age <= 0;
            state <= GRANT;
          end else begin
            ack_src <= 1;
            state   <= ACTIVE;
          end
        end
        GRANT: begin
          grant_age <= grant_age + 1'b1;
          if (reserve_done) begin
            owned_mask <= credit_mask;
            observation_token <= credit_token;
            observation_window_open <= window_open_cpu;
            observation_window_close <= window_close_cpu;
            result_src <= credit_token == reserve_token &&
                            (credit_mask & reserve_mask) == reserve_mask;
            state <= SETTLE1;
          end else if (!ASYNC_RESERVATION && grant_age == 3) begin
            // A lost done must not orphan a grant with our token.
            if (credit_token == reserve_token) owned_mask <= credit_mask;
            ack_src <= 1;
            state   <= ACTIVE;
          end
        end
        SETTLE1: state <= SETTLE2;
        SETTLE2:
        if (receiver_ready || !result_src || end_req_sync_src[1] ||
                    freeze_req_sync_src[1] || binding_fence_src || !req_sync_src[1]) begin
          // Reservation reloads the per-event PHY seed. Queue credit
          // alone does not certify completion of that configuration.
          // Wait for live PHY readiness; CLOSE/FREEZE still settle
          // a failed grant, retaining its credit for normal drain.
          result_src <= result_src && receiver_ready &&
                        (reservation_ok & reserve_mask) == reserve_mask &&
                        !freeze_req_sync_src[1] && !binding_fence_src && !end_req_sync_src[1];
          enable_src <= result_src && receiver_ready && !end_req_sync_src[1] &&
                        !freeze_req_sync_src[1] && !binding_fence_src &&
                        (reservation_ok & reserve_mask) == reserve_mask;
          ack_src <= 1;
          state <= ACTIVE;
        end
        ACTIVE: begin
          if (end_req_sync_src[1]) enable_src <= 0;
          // ACK stays high even on abort until the CPU has seen it.
          if (!req_sync_src[1]) begin
            enable_src <= 0;
            state <= DRAIN;
          end
        end
        DRAIN:
        if (groups_drained_src) begin
          if (FINAL_OBSERVATION) begin
            if (observation_ready) begin
              observation_request <= 1;
              state <= OBSERVE;
            end
          end else if (!ACK_RETIRE || retire_ready) begin
            observation_retire <= owned_mask & ~observation_valid;
            retire_pending <= ACK_RETIRE && (|(owned_mask & ~observation_valid));
            state <= RETIRE;
          end
        end
        OBSERVE:
        if (observation_done) begin
          if (observation_error) retire_error_src <= 1;
          else begin
            final_mask <= final_observation_valid;
            state <= DISPOSE;
          end
        end
        DISPOSE:
        if (!ACK_RETIRE || retire_ready) begin
          observation_retire <= owned_mask & ~final_mask;
          retire_pending <= ACK_RETIRE && (|(owned_mask & ~final_mask));
          state <= RETIRE;
        end
        RETIRE: begin
          if (!retire_pending || (retire_done && retire_code == 0)) begin
            format_trigger <= 1;
            retire_pending <= 0;
            ack_src <= 0;
            state <= IDLE;
          end else if (retire_done) begin
            // Rejection is not retirement. Keep the EVENT pinned
            // for explicit recovery, never auto-retry or format.
            retire_error_src <= 1;
          end
        end
        default: state <= IDLE;
      endcase
      // FREEZE closes admission on the same edge that registers freeze_src.
      if (freeze_req_sync_src[1] || binding_fence_src) enable_src <= 0;
    end
  end
endmodule
