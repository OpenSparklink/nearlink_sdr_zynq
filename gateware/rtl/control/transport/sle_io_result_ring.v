// SPDX-License-Identifier: AGPL-3.0-only
// HP1 is the sole reader. An operation-3 read pins the head identity until
// the post-CQ ACK. RELEASE and payload reads never advance the consumer.
// State strobes come from the transport so the two RAMs add no handshakes.
module sle_io_result_ring #(
    parameter integer SECURITY_ENABLED = 0
) (
    input wire s_axi_aclk,
    input wire s_axi_aresetn,
    input wire clear_session,
    input wire publish_find,
    input wire publish_word,
    input wire publish_ctr,
    input wire [1:0] kind,
    input wire obs_slot,
    output wire publish_complete,
    output wire last_word,
    output wire last_counter,
    output reg [6:0] nonrx_count,
    output reg [6:0] rx_count,
    // CPU-domain receipt fields. The two slot vectors have slot 0 in the low bits.
    input wire [15:0] event_tag,
    input wire [15:0] selected_tag,
    input wire was_prepared,
    input wire was_taken,
    input wire [3:0] status,
    input wire [5:0] reason,
    input wire [5:0] fault_reason,
    input wire [31:0] accepted,
    input wire [31:0] prepared_at,
    input wire [31:0] prepare_slack,
    input wire [31:0] final_first_take_cpu,
    input wire [31:0] final_last_take_cpu,
    input wire [143:0] final_obs_cpu,
    input wire [21:0] final_len_cpu,
    input wire [31:0] final_generation,
    input wire mode_bidir,
    input wire final_link_cpu,
    input wire final_ack_cpu,
    input wire final_secure_cpu,
    input wire final_plain_duplicate_cpu,
    input wire [3:0] final_link_bits_cpu,
    input wire [63:0] final_link_seq_cpu,
    input wire [15:0] final_ack_tag_cpu,
    input wire [79:0] final_counters_cpu,
    // Head fetch, CQ stream and consumer acknowledgement.
    input wire read_head,
    input wire ring_copy,
    input wire ctr_read,
    input wire ctr_copy,
    input wire pop_result,
    input wire bound,
    output reg [1:0] found_kind,
    output reg found_slot,
    output reg found_frame,
    output reg [15:0] found_event,
    input wire [3:0] word_index,
    input wire [31:0] header_word,
    output wire [3:0] result_word_index,
    output wire [31:0] response_word,
    // RX payload cache. DMA addresses and slot addresses wrap at 512 words.
    input wire slot_copy,
    input wire [8:0] copy_index,
    input wire [31:0] rx_slot_data_cpu,
    input wire dma_response_read,
    input wire [8:0] dma_response_addr,
    output reg [31:0] response_q
);
  reg [5:0] oldest, producer, cursor;
  reg [31:0] ring_q;
  reg [15:0] next_seq;
  reg [ 2:0] ring_word;
  reg [ 1:0] ctr_word;
  assign last_word = ring_word == 7;
  assign last_counter = ctr_word == 2;
  assign publish_complete = SECURITY_ENABLED ? publish_ctr && last_counter : publish_word && last_word;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      next_seq <= 1;
      oldest <= 0;
      producer <= 0;
      nonrx_count <= 0;
      rx_count <= 0;
    end else if (clear_session) begin
      oldest <= 0;
      producer <= 0;
      nonrx_count <= 0;
      rx_count <= 0;
    end else if (publish_complete) begin
      producer <= producer + 1'b1;
      // A live sequence is one of at most 64 consecutive nonzero
      // numbers. In-order removal guarantees no alias across 65535 -> 1.
      next_seq <= (&next_seq) ? 16'd1 : next_seq + 1'b1;
      if (kind == 1) rx_count <= rx_count + 1'b1;
      else nonrx_count <= nonrx_count + 1'b1;
    end else if (pop_result) begin
      oldest <= oldest + 1'b1;
      if (found_kind == 1) rx_count <= rx_count - 1'b1;
      else nonrx_count <= nonrx_count - 1'b1;
    end
  end

  // Synchronous read and copy alternate. Only receipt word 0 and word 6
  // update the latched head, even if publication resumes before the ACK.
  always @(posedge s_axi_aclk) begin
    if (s_axi_aresetn) begin
      if (read_head || publish_find) begin
        cursor <= read_head ? oldest : producer;
        ring_word <= 0;
      end else if (publish_word || ring_copy) begin
        if (!last_word) ring_word <= ring_word + 1'b1;
        else if (SECURITY_ENABLED) ctr_word <= 0;
      end else if ((publish_ctr || ctr_copy) && !last_counter) ctr_word <= ctr_word + 1'b1;
      if (ring_copy) begin
        if (ring_word == 0) begin
          found_kind  <= ring_q[27:26];
          found_frame <= ring_q[28];
          found_event <= ring_q[15:0];
        end
        if (ring_word == 6) found_slot <= ring_q[31];
      end
    end
  end

  reg [31:0] ring_data;
  // Stage the selected fields once per RX receipt, off the ring write mux.
  reg [71:0] selected_obs;
  reg [10:0] selected_length;
  reg [15:0] selected_generation;
  always @(posedge s_axi_aclk)
    if (publish_find && kind == 1) begin
      selected_obs <= final_obs_cpu[obs_slot*72+:72];
      selected_length <= final_len_cpu[obs_slot*11+:11];
      selected_generation <= final_generation[obs_slot*16+:16];
    end
  wire [127:0] obs = {selected_obs[71:32], 56'd0, selected_obs[31:0]};
  wire peer_link = !obs_slot && final_link_cpu;
  wire peer_header = peer_link && mode_bidir;
  wire peer_ack = peer_header && final_ack_cpu;
  // Only the peer observation can carry an authenticated payload. The first
  // duplicate after the plaintext-to-CCM handoff may still be a plain retry.
  wire protected_peer = SECURITY_ENABLED && final_secure_cpu && kind == 1 && !obs_slot;
  wire [2:0] mic_verdict = !protected_peer || final_plain_duplicate_cpu ? 3'd0 :
      obs[123:116] == 8'd13 ? 3'd3 :
      peer_link && (obs[127] || final_link_bits_cpu[3]) && obs[115:108] == 8'h22 ? 3'd2 : 3'd0;
  always @* begin
    ring_data = 0;
    case (ring_word)
      0:
      case (kind)
        0:
        ring_data = {
          was_taken, was_prepared, was_prepared, was_taken, kind, reason, status, event_tag
        };
        1:
        ring_data = {
          peer_ack,
          peer_header,
          peer_link,
          obs[127],
          kind,
          obs[121:116],
          1'b0,
          obs[126:124],
          event_tag
        };
        default: ring_data = {4'd0, kind, fault_reason, 4'd4, 16'd0};
      endcase
      1: ring_data = kind == 0 ? accepted : kind == 1 ? obs[31:0] : 0;
      2: ring_data = kind == 0 ? (was_prepared ? prepared_at : 0) : kind == 1 ? obs[31:0] : 0;
      3:
      ring_data=kind==0 ? (was_taken ? final_first_take_cpu : 0) : peer_link && kind==1 ? final_link_seq_cpu[31:0] : 0;
      4:
      ring_data=kind==0 ? (was_taken ? final_last_take_cpu : 0) : peer_link && kind==1 ? final_link_seq_cpu[63:32] : 0;
      5:
      ring_data=kind==0 ? {16'd0,selected_tag} : kind==1 ?
        {peer_ack ? final_ack_tag_cpu : 16'd0,selected_generation} : 0;
      6:
      ring_data=kind==0 ? (was_prepared ? prepare_slack : 0) : kind==1 ?
        {obs_slot,selected_length,obs[107:88]} : 0;
      7:
      ring_data = {
        1'b0,
        mic_verdict,
        kind == 1 && peer_link ? final_link_bits_cpu : 4'd0,
        kind == 1 ? obs[115:108] : 8'd0,
        next_seq
      };
    endcase
  end
  // Each entry has eight receipt words below address 512 and, in a secure
  // build, three counter words at the matching index in the upper half.
  (* ram_style="block" *)reg [31:0] result_ring  [0:1023];
  reg [31:0] counter_data;
  always @* begin
    counter_data = 0;
    if (protected_peer && peer_link) begin
      case (ctr_word)
        0: counter_data = final_counters_cpu[31:0];
        1: counter_data = final_counters_cpu[71:40];
        2: counter_data = {1'b1, 15'd0, final_counters_cpu[79:72], final_counters_cpu[39:32]};
        default: ;
      endcase
    end
  end
  wire counter_access = SECURITY_ENABLED && (publish_ctr || ctr_read || ctr_copy);
  wire [9:0] ring_addr = {counter_access, cursor, counter_access ? {1'b0, ctr_word} : ring_word};
  always @(posedge s_axi_aclk) begin
    if (publish_word || (SECURITY_ENABLED && publish_ctr))
      result_ring[ring_addr] <= counter_access ? counter_data : ring_data;
    else ring_q <= result_ring[ring_addr];
  end
  assign result_word_index = ctr_copy ? 4'd8 + {2'd0, ctr_word} :
      ring_copy ? {1'b0, ring_word} : word_index;
  assign response_word = ctr_copy ? (bound ? ring_q : 32'd0) : ring_copy ? ring_q : header_word;

  (* ram_style="block" *) reg [31:0] response[0:511];
  // CQ headers are streamed directly. The DMA address counts from word
  // four, so rotate both addresses modulo 512 for a payload-only RAMB18.
  wire [8:0] payload_word_address = copy_index + 9'd4;
  always @(posedge s_axi_aclk) if (slot_copy) response[payload_word_address] <= rx_slot_data_cpu;
  always @(posedge s_axi_aclk) if (dma_response_read) response_q <= response[dma_response_addr];
endmodule
