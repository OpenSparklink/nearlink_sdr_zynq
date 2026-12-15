// SPDX-License-Identifier: AGPL-3.0-only
// Host ownership of two RX banks. Only the producer can publish a bank.
// Cancel flushes the legacy FIFO but never revokes a retained COPY grant.
module sle_phy_rx_slot_owner #(
    parameter integer RETAIN_SLOTS = 0
) (
    input wire clk,
    input wire queue_rst,
    input wire live,
    input wire push,
    input wire tail,
    input wire frame_ready,
    output wire frame_valid,
    output reg [1:0] count,
    output reg head,
    output wire read_slot,
    output wire pop,
    output wire reclaim,
    output wire reclaim_slot,
    output wire slot_available,
    output wire free_slot,
    output wire host_drained,
    output wire host_transport_idle,
    input wire slot_request,
    input wire [2:0] slot_op,
    input wire slot_index,
    input wire [31:0] slot_generation,
    output reg slot_ready,
    output reg slot_done,
    // 0 OK, 1 stale/unoccupied, 2 not ready/released, 3 invalid operation.
    output reg [1:0] slot_code,
    // COPY pins the read bank until the copier pulses copy_done AFTER its last
    // snapshot write. RELEASE forbids new COPY but never revokes a pinned one.
    input wire copy_done,
    output reg [1:0] held,
    output reg [1:0] exhausted,  // permanently unavailable after generation exhaustion
    output reg [1:0] release_requested,
    output reg [1:0] all_results_acked,
    output reg [1:0] copy_in_progress,
    output reg [1:0] producer_drained,
    output reg [31:0] generation0,
    output reg [31:0] generation1,
    output reg published,
    output reg published_slot
);
  reg copy_slot;
  assign read_slot = RETAIN_SLOTS ? copy_slot : head;
  assign frame_valid = RETAIN_SLOTS ? (|held) : live && count != 0;
  assign pop = RETAIN_SLOTS ? reclaim : frame_valid && frame_ready;
  assign slot_available = RETAIN_SLOTS ? (held | exhausted) != 2'b11 : count < 2;
  assign free_slot = RETAIN_SLOTS ? held[0] || exhausted[0] : tail;
  assign host_transport_idle = slot_ready && !slot_request;
  assign host_drained = !(|copy_in_progress) && host_transport_idle;

  // Simultaneous publication/consumption preserves occupancy. In retained
  // mode the younger bank may be reclaimed without moving the oldest bit.
  always @(posedge clk) begin
    if (RETAIN_SLOTS ? queue_rst : !live) begin
      count <= 0;
      head  <= 0;
    end else begin
      case ({
        push, pop
      })
        2'b10: count <= count + 1'b1;
        2'b01: count <= count - 1'b1;
        default: begin
        end
      endcase
      if (pop && (!RETAIN_SLOTS || head == reclaim_slot)) head <= ~head;
      if (RETAIN_SLOTS && push && (count == 0 || (pop && count == 1))) head <= tail;
    end
  end

  generate
    if (RETAIN_SLOTS) begin : retained
      localparam [2:0] C_IDLE = 0, C_MATCH = 1, C_APPLY = 2, C_FREE = 3, C_DONE = 4;
      reg [2:0] command_state, op;
      reg index, matched;
      assign reclaim_slot = index;
      // Never recycle a wrapped generation into an old identity. Exhausted
      // banks remain unavailable until reset; software must end the instance.
      wire [31:0] current_generation = index ? generation1 : generation0;
      wire [31:0] next_generation = current_generation + 1'b1;
      // Both the idle scanner and C_FREE sample the same ownership facts.
      wire releasable = release_requested[index] && all_results_acked[index] &&
          !copy_in_progress[index] && producer_drained[index];
      assign reclaim = (command_state == C_FREE || command_state == C_IDLE) &&
          held[index] && releasable;
      always @(posedge clk) begin
        if (queue_rst) begin
          copy_slot <= 0;
          held <= 0;
          release_requested <= 0;
          all_results_acked <= 0;
          copy_in_progress <= 0;
          producer_drained <= 0;
          generation0 <= 0;
          generation1 <= 0;
          published <= 0;
          published_slot <= 0;
          exhausted <= 0;
          command_state <= C_IDLE;
          op <= 0;
          index <= 0;
          matched <= 0;
          slot_ready <= 1;
          slot_done <= 0;
          slot_code <= 0;
        end else begin
          published <= push;
          slot_done <= 0;
          if (push) begin
            held[tail] <= 1;
            release_requested[tail] <= 0;
            all_results_acked[tail] <= 0;
            copy_in_progress[tail] <= 0;
            producer_drained[tail] <= 0;
            published_slot <= tail;
          end
          if (pop) begin
            held[index] <= 0;
            if (&current_generation) exhausted[index] <= 1;
            else if (index) generation1 <= next_generation;
            else generation0 <= next_generation;
          end
          // Copy completion has its own pin, so ACK/RELEASE may be
          // processed while the shared read bank is pinned. A completion
          // arriving during another command is remembered in the facts;
          // the idle scanner eventually reclaims either eligible bank.
          if (copy_done) copy_in_progress[copy_slot] <= 0;
          case (command_state)
            C_IDLE: begin
              if (slot_request && slot_ready) begin
                op <= slot_op;
                index <= slot_index;
                slot_ready <= 0;
                command_state <= C_MATCH;
              end else begin
                index <= ~index;
              end
            end
            C_MATCH: begin
              // The requester holds its source-registered arguments through
              // done; avoid a redundant 32-bit generation shadow here.
              matched <= held[index] && slot_generation == current_generation;
              command_state <= C_APPLY;
            end
            C_APPLY: begin
              slot_code <= 0;
              if (!matched) slot_code <= 1;
              else
                case (op)
                  0:
                  if (release_requested[index] || (|copy_in_progress)) slot_code <= 2;
                  else begin
                    copy_slot <= index;
                    copy_in_progress[index] <= 1;
                  end
                  1: all_results_acked[index] <= 1;
                  2: release_requested[index] <= 1;
                  3: producer_drained[index] <= 1;
                  4: if (!releasable) slot_code <= 2;
                  default: slot_code <= 3;
                endcase
              slot_done <= 1;
              command_state <= matched && op <= 4 ? C_FREE : C_DONE;
            end
            C_FREE: begin
              // Generation was checked before any operation. Background
              // reclamation uses only current source-domain facts. A
              // COPY request coinciding with reclaim is validated later
              // against the advanced generation and is rejected.
              command_state <= C_DONE;
            end
            C_DONE: begin
              slot_ready <= 1;
              command_state <= C_IDLE;
            end
            default: command_state <= C_IDLE;
          endcase
        end
      end
    end else begin : legacy
      assign reclaim = 1'b0;
      assign reclaim_slot = 1'b0;
      always @(posedge clk)
        {slot_ready, slot_done, slot_code, held, exhausted, release_requested,
                 all_results_acked, copy_in_progress, producer_drained,
                 generation0, generation1, published, published_slot,
                 copy_slot} <= 0;
    end
  endgenerate
endmodule
