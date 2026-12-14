// SPDX-License-Identifier: AGPL-3.0-only
// Serialized CPU object PREPARE <-> source SEC mailbox. Job identity is held
// through terminal ACK; each byte/read uses a separate held-bundle toggle.
// An acknowledged current/lookahead cache is reused only with the same FRAME
// generation and SECURITY ref. No new reservation/encryption for retransmit.
// All source-side ports share source_clk with the single actual owner/cache.
module sle_io_sec_tx #(
    parameter integer FRAME_WIDTH = 64
) (
    input wire switch_src,
    input wire [65:0] restored_meta,
    output wire [65:0] candidate_meta,
    input wire cpu_clk,
    cpu_resetn,
    clear_cpu,
    input wire request_cpu,
    input wire [FRAME_WIDTH-1:0] frame_cpu,
    input wire [31:0] generation_cpu,
    input wire [95:0] security_cpu,
    input wire [10:0] length_cpu,
    output wire ready_cpu,
    idle_cpu,
    output reg done_cpu,
    failed_cpu,
    sn_cpu,
    nesn_cpu,
    input wire byte_valid_cpu,
    byte_last_cpu,
    input wire [7:0] byte_cpu,
    output wire byte_ready_cpu,
    input wire read_cpu,
    input wire [10:0] read_index_cpu,
    output wire read_ready_cpu,
    output reg read_valid_cpu,
    output reg [7:0] read_data_cpu,
    input wire read_accept_cpu,
    input wire source_clk,
    source_resetn,
    enable_src,
    reset_src,
    destroy_src,
    quiesce_src,
    input wire [95:0] expected_security_src,
    input wire current_valid_src,
    current_sn_src,
    lookahead_valid_src,
    lookahead_sn_src,
    expected_nesn_src,
    input wire [63:0] current_id_src,
    lookahead_id_src,
    output wire job_src,
    output reg [FRAME_WIDTH-1:0] frame_src,
    output reg [95:0] security_src,
    output reg [10:0] length_src,
    input wire job_ready_src,
    job_reject_src,
    cached_src,
    cache_slot_src,
    output wire byte_valid_src,
    byte_last_src,
    output wire [7:0] byte_src,
    input wire byte_ready_src,
    input wire result_src,
    result_failed_src,
    output reg result_ack_src,
    output wire read_src,
    output wire [10:0] read_index_src,
    input wire read_ready_src,
    read_valid_src,
    input wire [7:0] read_data_src,
    output wire read_accept_src,
    access_settled_src
);
  reg [11+96+32+FRAME_WIDTH-1:0] job_bundle_cpu;
  reg [ 31:0] generation_src;
  reg job_toggle, job_busy_cpu, last_success_cpu;
  reg io_toggle, io_busy_cpu, io_is_read_cpu;
  reg [20:0] io_bundle_cpu;
  (* ASYNC_REG="TRUE" *) reg [1:0] job_sync, job_ack_sync, accepted_sync, io_sync, io_ack_sync;
  reg job_ack, accepted_src, io_ack;
  reg job_active, job_eval, job_issued;
  reg reusable_q, exact_security_q, cache_slot_q;
  reg answer_failed, answer_sn, answer_nesn;
  reg [31:0] cache_generation [0:1];
  reg [ 1:0] generation_valid;
  reg io_active, io_sent;
  reg [20:0] io_bundle_src;
  reg [7:0] answer_byte;
  reg answer_io_failed;
  for (genvar b = 0; b < 2; b = b + 1)
    assign candidate_meta[b*33+:33] = {generation_valid[b], cache_generation[b]};
  wire usable = enable_src && !reset_src && !destroy_src;
  wire exact_security = security_src == expected_security_src;
  wire known = (current_valid_src && frame_src == current_id_src) ||
        (lookahead_valid_src && frame_src == lookahead_id_src);
  wire reusable = cached_src && known;
  assign ready_cpu = cpu_resetn && !clear_cpu && !job_busy_cpu && !io_busy_cpu && !read_valid_cpu;
  assign idle_cpu = !job_busy_cpu && !io_busy_cpu && !read_valid_cpu;
  assign byte_ready_cpu = cpu_resetn && job_busy_cpu && accepted_sync[1] && !io_busy_cpu && !clear_cpu;
  assign read_ready_cpu = cpu_resetn && !job_busy_cpu && last_success_cpu && !io_busy_cpu &&
        !read_valid_cpu && !clear_cpu;
  assign job_src = job_active && job_eval && !job_issued && usable && !quiesce_src && exact_security_q && !reusable_q;
  assign byte_valid_src = io_active && !io_bundle_src[20] && job_issued && usable;
  assign byte_src = io_bundle_src[7:0];
  assign byte_last_src = io_bundle_src[8];
  assign read_src = io_active && io_bundle_src[20] && !io_sent && usable;
  assign read_index_src = io_bundle_src[10:0];
  assign read_accept_src = io_active && io_sent && read_valid_src;
  assign access_settled_src = !io_active && io_sync[1] == io_ack;
  always @(posedge cpu_clk or negedge cpu_resetn) begin
    if (!cpu_resetn) begin
      job_bundle_cpu <= 0;
      job_toggle <= 0;
      job_busy_cpu <= 0;
      last_success_cpu <= 0;
      io_toggle <= 0;
      io_busy_cpu <= 0;
      io_bundle_cpu <= 0;
      io_is_read_cpu <= 0;
      job_ack_sync <= 0;
      accepted_sync <= 0;
      io_ack_sync <= 0;
      done_cpu <= 0;
      failed_cpu <= 0;
      sn_cpu <= 0;
      nesn_cpu <= 0;
      read_valid_cpu <= 0;
      read_data_cpu <= 0;
    end else begin
      job_ack_sync <= {job_ack_sync[0], job_ack};
      accepted_sync <= {accepted_sync[0], accepted_src};
      io_ack_sync <= {io_ack_sync[0], io_ack};
      done_cpu <= 0;
      if (request_cpu && ready_cpu) begin
        job_bundle_cpu <= {length_cpu, security_cpu, generation_cpu, frame_cpu};
        job_toggle <= !job_toggle;
        job_busy_cpu <= 1;
        failed_cpu <= 0;
        last_success_cpu <= 0;
      end
      if (job_busy_cpu && job_ack_sync[1] == job_toggle) begin
        done_cpu <= 1;
        failed_cpu <= answer_failed;
        sn_cpu <= answer_sn;
        nesn_cpu <= answer_nesn;
        job_busy_cpu <= 0;
        last_success_cpu <= !answer_failed && !clear_cpu;
        job_bundle_cpu <= 0;
      end
      if (byte_valid_cpu && byte_ready_cpu) begin
        io_bundle_cpu <= {12'd0, byte_last_cpu, byte_cpu};
        io_is_read_cpu <= 0;
        io_toggle <= !io_toggle;
        io_busy_cpu <= 1;
      end else if (read_cpu && read_ready_cpu) begin
        io_bundle_cpu <= {1'b1, 9'd0, read_index_cpu};
        io_is_read_cpu <= 1;
        io_toggle <= !io_toggle;
        io_busy_cpu <= 1;
      end
      if (io_busy_cpu && io_ack_sync[1] == io_toggle) begin
        io_busy_cpu   <= 0;
        io_bundle_cpu <= 0;
        if (answer_io_failed) begin
          failed_cpu <= 1;
          last_success_cpu <= 0;
        end
        if (io_is_read_cpu && !clear_cpu) begin
          read_valid_cpu <= 1;
          read_data_cpu  <= answer_io_failed ? 8'd0 : answer_byte;
        end
      end
      if (read_valid_cpu && read_accept_cpu) begin
        read_valid_cpu <= 0;
        read_data_cpu  <= 0;
      end
      if (clear_cpu) begin
        last_success_cpu <= 0;
        read_valid_cpu <= 0;
        read_data_cpu <= 0;
      end
    end
  end
  integer bank;
  always @(posedge source_clk or negedge source_resetn) begin
    if (!source_resetn) begin
      job_sync <= 0;
      io_sync <= 0;
      job_ack <= 0;
      io_ack <= 0;
      accepted_src <= 0;
      job_active <= 0;
      job_eval <= 0;
      job_issued <= 0;
      reusable_q <= 0;
      exact_security_q <= 0;
      cache_slot_q <= 0;
      frame_src <= 0;
      generation_src <= 0;
      security_src <= 0;
      length_src <= 0;
      answer_failed <= 0;
      answer_sn <= 0;
      answer_nesn <= 0;
      generation_valid <= 0;
      cache_generation[0] <= 0;
      cache_generation[1] <= 0;
      result_ack_src <= 0;
      io_active <= 0;
      io_sent <= 0;
      io_bundle_src <= 0;
      answer_byte <= 0;
      answer_io_failed <= 0;
    end else begin
      job_sync <= {job_sync[0], job_toggle};
      io_sync <= {io_sync[0], io_toggle};
      // A revoked job may still return a terminal result after scrubbing.
      result_ack_src <= result_src && !result_ack_src;
      if (switch_src) begin
        for (bank = 0; bank < 2; bank = bank + 1)
        {generation_valid[bank], cache_generation[bank]} <= restored_meta[bank*33+:33];
      end else if (reset_src) begin
        generation_valid <= 0;
        cache_generation[0] <= 0;
        cache_generation[1] <= 0;
        if (!job_active && !io_active) begin
          frame_src <= 0;
          generation_src <= 0;
          security_src <= 0;
          length_src <= 0;
          answer_byte <= 0;
        end
      end
      if (!job_active && job_sync[1] != job_ack) begin
        {length_src, security_src, generation_src, frame_src} <= job_bundle_cpu;
        job_active <= 1;
        job_eval <= 0;
        job_issued <= 0;
        accepted_src <= 0;
      end else if (job_active) begin
        // DESTROY aborts a live seal through its normal terminal result.
        // Reset or disable can discard it before a result reaches this port.
        if (reset_src || !enable_src || (!job_issued && (destroy_src || quiesce_src)) ||
            (job_src && job_reject_src)) begin
          answer_failed <= 1;
          job_ack <= job_sync[1];
          job_active <= 0;
          job_issued <= 0;
          accepted_src <= 0;
        end else if (!job_eval) begin
          // Sample the owner/cache lookup after the mailbox identity settles.
          // The offer back to the owner uses only this registered decision.
          reusable_q <= reusable;
          exact_security_q <= exact_security;
          cache_slot_q <= cache_slot_src;
          job_eval <= 1;
        end else if (!job_issued && (!exact_security_q || reusable_q)) begin
          answer_failed <= !exact_security_q || !reusable || !exact_security ||
              cache_slot_src != cache_slot_q || !generation_valid[cache_slot_q] ||
              cache_generation[cache_slot_q] != generation_src;
          answer_sn <= current_valid_src && frame_src == current_id_src ? current_sn_src : lookahead_sn_src;
          answer_nesn <= expected_nesn_src;
          job_ack <= job_sync[1];
          job_active <= 0;
        end else if (job_src && job_ready_src) begin
          job_issued   <= 1;
          accepted_src <= 1;
        end else if (job_issued && (result_src || job_reject_src)) begin
          // QUIESCE fences admission. An issued seal runs through scrub/ACK.
          answer_failed <= result_failed_src || job_reject_src || destroy_src;
          answer_sn <= current_valid_src && frame_src == current_id_src ? current_sn_src : lookahead_sn_src;
          answer_nesn <= expected_nesn_src;
          job_ack <= job_sync[1];
          job_active <= 0;
          job_issued <= 0;
          accepted_src <= 0;
          if (result_src && !result_failed_src && !job_reject_src && !destroy_src) begin
            cache_generation[cache_slot_src] <= generation_src;
            generation_valid[cache_slot_src] <= 1;
          end
        end
      end
      if (!io_active && io_sync[1] != io_ack) begin
        io_bundle_src <= io_bundle_cpu;
        io_active <= 1;
        io_sent <= 0;
      end else if (io_active) begin
        if (!usable || (!io_bundle_src[20] && !job_issued)) begin
          answer_io_failed <= 1;
          answer_byte <= 0;
          io_ack <= io_sync[1];
          io_active <= 0;
          io_bundle_src <= 0;
        end else if (byte_valid_src && byte_ready_src) begin
          answer_io_failed <= 0;
          answer_byte <= 0;
          io_ack <= io_sync[1];
          io_active <= 0;
          io_bundle_src <= 0;
        end else if (read_src && read_ready_src) io_sent <= 1;
        else if (read_accept_src) begin
          answer_io_failed <= 0;
          answer_byte <= read_data_src;
          io_ack <= io_sync[1];
          io_active <= 0;
          io_bundle_src <= 0;
        end
      end
    end
  end
endmodule
