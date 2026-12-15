// SPDX-License-Identifier: AGPL-3.0-only

module sle_io_fastlock (
    input wire cpu_clk,
    input wire cpu_resetn,
    input wire source_clk,
    input wire source_resetn,
    input wire write,
    input wire [3:0] write_word,
    input wire [3:0] read_word,
    input wire [31:0] write_data,
    output reg [31:0] read_data,
    input wire arm_allowed_cpu,
    input wire stop_cpu,
    output wire quiet_cpu,
    output wire pending_cpu,
    output wire ready_cpu,
    output wire irq_event_cpu,
    output wire owned_cpu,
    input wire [63:0] now_src,
    input wire time_valid_src,
    input wire idle_src,
    output reg select_owned_src,
    output reg [2:0] select_slot_src
);
  localparam [2:0] IDLE = 0, PENDING = 1, READY = 2, LATE = 3, CANCELED = 4, FAULT = 5,
      REJECTED = 6;
  localparam [63:0] SETTLE_SAMPLES = 64'd16000;
  localparam [31:0] ARM = 1, CANCEL = 2, ACK = 3, STAGE = 4, COMMIT = 5, DISCARD = 6;

  // The CPU domain owns the ring and its receipts. Only the armed head of
  // the execution queue crosses to the sample domain, through a held mailbox.
  reg [3:0] head, issue, committed, staged;
  (* ram_style = "distributed" *) reg [63:0] start_ring[0:7];
  reg [63:0] head_start, issue_start;
  reg head_fetched, issue_fetched;
  reg [31:0] token_ring [0:7];
  reg [ 2:0] slot_ring  [0:7];
  reg [ 3:0] result_ring[0:7];
  reg [63:0] start_shadow, ready_shadow;
  reg [31:0] token_shadow, applied_token;
  reg [2:0] slot_shadow, applied_slot;
  reg launched, completing, aborting, stage_error, commit_ok;
  (* KEEP = "TRUE" *) reg [3:0] result_cpu;
  reg request_cpu, cancel_cpu, stop_request_cpu;
  (* KEEP = "TRUE" *) reg [63:0] start_cpu, ready_at_cpu;
  (* KEEP = "TRUE" *) reg [2:0] slot_cpu;
  (* ASYNC_REG = "TRUE" *) reg [1:0] done_sync_cpu, owned_sync_cpu, select_sync_cpu;
  (* ASYNC_REG = "TRUE" *) reg [1:0] request_sync_src, cancel_sync_src, stop_sync_src;
  reg select_change_src, select_seen_cpu;
  reg seen_src, done_src, running_src, started_src;
  (* KEEP = "TRUE" *) reg [3:0] result_src;
  (* KEEP = "TRUE" *) reg [63:0] start_src, ready_at_src;
  (* KEEP = "TRUE" *) reg [2:0] slot_src;

  wire nonempty = head != committed;
  wire receipt = head != issue && head_fetched;
  wire [3:0] result_head = receipt ? result_ring[head[2:0]] :
      {1'b0, nonempty ? PENDING : stage_error ? REJECTED : IDLE};
  reg [2:0] previous_status;
  reg [3:0] previous_head;
  reg previous_ready;
  assign irq_event_cpu = ready_cpu != previous_ready || (result_head[2:0] > PENDING &&
      (result_head[2:0] != previous_status || (receipt && head != previous_head)));
  wire [3:0] reserved_count = staged - head;
  wire [64:0] settle_end = {1'b0, start_shadow} + {1'b0, SETTLE_SAMPLES};
  wire valid_plan = reserved_count < 4'd8 && token_shadow != 0 &&
      settle_end == {1'b0, ready_shadow};
  wire do_abort = aborting || stop_cpu || (write && write_word == 2 && write_data == CANCEL);
  wire stage_accept = write && write_word == 2 &&
      (write_data == STAGE || write_data == ARM) && !do_abort && arm_allowed_cpu &&
      valid_plan && (write_data != ARM || staged == committed);
  wire acknowledge = write && write_word == 2 && write_data == ACK && receipt;
  wire [3:0] next_head = head + {3'd0, acknowledge};
  wire fetch_issue = !launched && issue != committed && !do_abort && !issue_fetched;

  // valid_plan guarantees a fixed, non-wrapping interval for every entry.
  wire [63:0] head_ready = head_start + SETTLE_SAMPLES;
  // The host port reads ahead on ACK and holds its output during writes.
  // The issue port fetches only committed entries, which cannot be overwritten
  // before ACK, and the separate mailbox holds the issued descriptor until done.
  always @(posedge cpu_clk) begin
    if (stage_accept) start_ring[staged[2:0]] <= start_shadow;
    else head_start <= start_ring[next_head[2:0]];
    if (fetch_issue) issue_start <= start_ring[issue[2:0]];
  end

  assign pending_cpu = nonempty && !receipt;
  assign owned_cpu = owned_sync_cpu[1];
  assign ready_cpu   = owned_cpu && receipt && result_head[2:0] == READY &&
      applied_token == token_ring[head[2:0]] && select_seen_cpu == select_sync_cpu[1];
  assign quiet_cpu = !owned_cpu && issue == committed && !launched;

  always @* begin
    read_data = 0;
    case (read_word)
      0: read_data = 32'h00020000;
      1: read_data = {27'd0, owned_cpu, result_head};
      8: read_data = nonempty ? token_ring[head[2:0]] : 0;
      9: read_data = result_head[3] ? head_start[31:0] : 0;
      10: read_data = result_head[3] ? head_start[63:32] : 0;
      11: read_data = result_head[2:0] == READY ? head_ready[31:0] : 0;
      12: read_data = result_head[2:0] == READY ? head_ready[63:32] : 0;
      13:
      read_data = {
        21'd0, applied_slot, commit_ok, stage_error, ready_cpu, launched, reserved_count
      };
      default: read_data = 0;
    endcase
  end

  always @(posedge cpu_clk) begin
    if (!cpu_resetn) begin
      head <= 0;
      previous_status <= IDLE;
      previous_head <= 0;
      previous_ready <= 0;
      issue <= 0;
      committed <= 0;
      staged <= 0;
      head_fetched <= 0;
      issue_fetched <= 0;
      request_cpu <= 0;
      cancel_cpu <= 0;
      stop_request_cpu <= 1;
      launched <= 0;
      completing <= 0;
      result_cpu <= 0;
      aborting <= 0;
      stage_error <= 0;
      commit_ok <= 0;
      applied_token <= 0;
      applied_slot <= 0;
      token_shadow <= 0;
      slot_shadow <= 0;
      start_shadow <= 0;
      ready_shadow <= 0;
      start_cpu <= 0;
      ready_at_cpu <= 0;
      slot_cpu <= 0;
      done_sync_cpu <= 0;
      owned_sync_cpu <= 0;
      select_sync_cpu <= 0;
      select_seen_cpu <= 0;
    end else begin
      previous_status <= result_head[2:0];
      previous_head   <= head;
      previous_ready  <= ready_cpu;
      if (!stage_accept) head_fetched <= next_head != committed;
      issue_fetched <= fetch_issue;
      done_sync_cpu <= {done_sync_cpu[0], done_src};
      owned_sync_cpu <= {owned_sync_cpu[0], select_owned_src};
      select_sync_cpu <= {select_sync_cpu[0], select_change_src};
      stop_request_cpu <= stop_cpu;
      if (select_seen_cpu != select_sync_cpu[1]) begin
        select_seen_cpu <= select_sync_cpu[1];
        applied_token   <= 0;
      end
      if (do_abort) begin
        staged    <= committed;
        aborting  <= issue != committed;
        cancel_cpu <= launched;
      end
      if (completing) begin
        result_ring[issue[2:0]] <= result_cpu;
        issue <= issue + 1'b1;
        launched <= 0;
        completing <= 0;
        cancel_cpu <= 0;
        if (result_cpu[2:0] == READY) begin
          applied_token <= token_ring[issue[2:0]];
          applied_slot  <= slot_cpu;
        end
      end else if (launched && done_sync_cpu[1] == request_cpu) begin
        result_cpu <= result_src;
        completing <= 1;
      end else if (!launched && issue != committed) begin
        if (do_abort) begin
          result_ring[issue[2:0]] <= {1'b0, CANCELED};
          issue <= issue + 1'b1;
        end else if (issue_fetched) begin
          start_cpu    <= issue_start;
          ready_at_cpu <= issue_start + SETTLE_SAMPLES;
          slot_cpu     <= slot_ring[issue[2:0]];
          request_cpu  <= !request_cpu;
          launched     <= 1;
        end
      end
      if (write) begin
        case (write_word)
          2: begin
            if (acknowledge) head <= next_head;
            if (write_data == DISCARD) begin
              staged <= committed;
              commit_ok <= 0;
              stage_error <= 0;
            end
            if (write_data == STAGE || write_data == ARM) begin
              commit_ok <= 0;
              if (!stage_accept) stage_error <= 1;
              else begin
                slot_ring[staged[2:0]] <= slot_shadow;
                token_ring[staged[2:0]] <= token_shadow;
                staged <= staged + 1'b1;
                if (write_data == ARM) begin
                  committed   <= staged + 1'b1;
                  commit_ok   <= 1;
                  stage_error <= 0;
                end
              end
            end
            if (write_data == COMMIT) begin
              commit_ok <= !do_abort && arm_allowed_cpu && !stage_error && staged != committed;
              if (!do_abort && arm_allowed_cpu && !stage_error) committed <= staged;
              else staged <= committed;
            end
          end
          3: slot_shadow <= write_data[2:0];
          4: start_shadow[31:0] <= write_data;
          5: start_shadow[63:32] <= write_data;
          6: ready_shadow[31:0] <= write_data;
          7: ready_shadow[63:32] <= write_data;
          8: token_shadow <= write_data;
          default: begin
          end
        endcase
      end
    end
  end

  task finish(input [2:0] result);
    begin
      running_src <= 0;
      done_src <= seen_src;
      result_src <= {started_src, result};
    end
  endtask

  wire receive_src = request_sync_src[1] != seen_src;
  wire at_start_src = now_src == start_src;
  wire recall_src = running_src && !started_src && !stop_sync_src[1] && time_valid_src &&
      !cancel_sync_src[1] && at_start_src && idle_src;
  always @(posedge source_clk) begin
    if (!source_resetn) begin
      start_src <= 0;
      ready_at_src <= 0;
      slot_src <= 0;
      started_src <= 0;
      select_slot_src <= 0;
    end else if (receive_src) begin
      start_src <= start_cpu;
      ready_at_src <= ready_at_cpu;
      slot_src <= slot_cpu;
      started_src <= 0;
    end else if (recall_src) begin
      select_slot_src <= slot_src;
      started_src <= 1;
    end else if (running_src && !select_owned_src) begin
      // The board mux drives both the GPIO data and its output enable.
      // Preload the first code while PS still owns the pins. After the
      // takeover only the registered slot changes, on the recall edge.
      select_slot_src <= slot_src;
    end
  end

  always @(posedge source_clk or negedge source_resetn) begin
    if (!source_resetn) begin
      request_sync_src <= 0;
      cancel_sync_src <= 0;
      stop_sync_src <= 0;
      seen_src <= 0;
      done_src <= 0;
      running_src <= 0;
      result_src <= {1'b0, FAULT};
      select_owned_src <= 0;
      select_change_src <= 0;
    end else begin
      request_sync_src <= {request_sync_src[0], request_cpu};
      cancel_sync_src <= {cancel_sync_src[0], cancel_cpu};
      stop_sync_src <= {stop_sync_src[0], stop_request_cpu};
      if (stop_sync_src[1]) select_owned_src <= 0;
      if (receive_src) begin
        seen_src <= request_sync_src[1];
        running_src <= 1;
      end else if (running_src) begin
        if (stop_sync_src[1]) finish(CANCELED);
        else if (!time_valid_src) finish(FAULT);
        else if (started_src) begin
          if (now_src == ready_at_src) finish(READY);
          else if (now_src > ready_at_src) finish(FAULT);
        end else if (cancel_sync_src[1]) finish(CANCELED);
        else if (now_src > start_src || (at_start_src && !idle_src)) finish(LATE);
        else if (at_start_src) begin
          select_owned_src  <= 1;
          select_change_src <= !select_change_src;
        end
      end
    end
  end
endmodule
