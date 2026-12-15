// SPDX-License-Identifier: AGPL-3.0-only
// LMAC serialized candidate command/ACK mailbox. The CPU holds the descriptor
// through ACK. The source side uses the LMAC offer controller.
// LMAC owns sequence/ACK state. This adapter never predicts peer ACKs.
// OFFER follows immutable object seal; PREPARED follows actual bit-bank load.
module sle_io_tx_owner (
    input wire switch_src,
    input wire [37:0] restored_meta,
    output wire [37:0] candidate_meta,
    input wire cpu_clk,
    cpu_resetn,
    input wire request_cpu,
    preparing_cpu,
    empty_cpu,
    bank_cpu,
    prepared_nesn_cpu,
    input wire [63:0] frame_cpu,
    output wire ready_cpu,
    output reg done_cpu,
    failed_cpu,
    sn_cpu,
    nesn_cpu,
    output wire [1:0] hold_cpu,
    input wire source_clk,
    source_resetn,
    input wire enable_src,
    reset_src,
    frozen_src,
    input wire current_valid_src,
    current_sn_src,
    input wire lookahead_valid_src,
    lookahead_sn_src,
    expected_nesn_src,
    input wire [63:0] current_id_src,
    lookahead_id_src,
    output wire reserve_src,
    seal_src,
    prepare_src,
    output reg [63:0] frame_src,
    output reg [38:0] counter_src,
    input wire reserve_accept_src,
    reserve_reject_src,
    reserve_sn_src,
    input wire [38:0] reserve_counter_src,
    input wire seal_accept_src,
    seal_reject_src,
    prepare_accept_src,
    prepare_reject_src,
    output wire current_bank_src,
    output wire response_bank_src,
    input wire response_valid_src,
    input wire [63:0] response_id_src,
    output wire snapshot_ready_src,
    snapshot_valid_src,
    snapshot_empty_src,
    output wire [63:0] snapshot_frame_src,
    output wire [1:0] prepared_nesn_src
);
  reg request_toggle, cpu_busy;
  reg [67:0] bundle_cpu;
  (* ASYNC_REG = "TRUE" *) reg [1:0] request_sync, ack_sync;
  (* ASYNC_REG = "TRUE" *) reg [1:0] hold_meta, hold_sync;
  reg ack_src, active_src, start_src;
  reg preparing_src, empty_src, bank_src, prepared_nesn_hold;
  reg answer_failed, answer_sn, answer_nesn;
  reg [63:0] bank_id[0:1];
  reg [1:0] bank_empty, bank_nesn, bank_prepared;
  reg [1:0] held_src;
  wire known = (current_valid_src && frame_src == current_id_src) ||
        (lookahead_valid_src && frame_src == lookahead_id_src);
  wire enabled = enable_src && !reset_src && !frozen_src;
  wire complete, failed;
  wire request_accepted = reserve_accept_src || seal_accept_src || prepare_accept_src;
  wire request_rejected = reserve_reject_src || seal_reject_src || prepare_reject_src;
  wire [1:0] held = {
    !bank_empty[1] && ((current_valid_src && bank_id[1] == current_id_src) ||
                           (lookahead_valid_src && bank_id[1] == lookahead_id_src)),
    !bank_empty[0] && ((current_valid_src && bank_id[0] == current_id_src) ||
                           (lookahead_valid_src && bank_id[0] == lookahead_id_src))
  };
  for (genvar b = 0; b < 2; b = b + 1)
    assign candidate_meta[b*19+:19] = {
      bank_id[b][15:0], bank_empty[b], bank_prepared[b], bank_nesn[b]
    };
  assign hold_cpu = hold_sync;
  assign ready_cpu = !cpu_busy && cpu_resetn;
  assign prepared_nesn_src = bank_nesn;
  assign snapshot_ready_src = !active_src && request_sync[1] == ack_src;
  assign snapshot_valid_src = enabled && snapshot_ready_src && bank_prepared[current_bank_src] &&
        (current_valid_src ? bank_id[current_bank_src] == current_id_src : bank_empty[current_bank_src]);
  assign snapshot_frame_src = bank_id[current_bank_src];
  assign snapshot_empty_src = bank_empty[current_bank_src];
  assign current_bank_src = current_valid_src ? bank_id[1] == current_id_src : bank_empty[1];
  assign response_bank_src = response_valid_src ? bank_id[1] == response_id_src : bank_empty[1];
  lmac_sle_lmac_offer_control sequence_control (
      .clk(source_clk),
      .reset(!source_resetn || reset_src),
      .clk_enable(1'b1),
      .request(start_src),
      .preparing(preparing_src),
      .known(known),
      .empty(empty_src),
      .accepted(request_accepted),
      .rejected(request_rejected),
      .cancel(!enabled),
      .reserve(reserve_src),
      .seal(seal_src),
      .prepare(prepare_src),
      .complete(complete),
      .failed(failed),
      .ce_out()
  );
  always @(posedge cpu_clk or negedge cpu_resetn) begin
    if (!cpu_resetn) begin
      request_toggle <= 0;
      cpu_busy <= 0;
      bundle_cpu <= 0;
      ack_sync <= 0;
      hold_meta <= 0;
      hold_sync <= 0;
      done_cpu <= 0;
      failed_cpu <= 0;
      sn_cpu <= 0;
      nesn_cpu <= 0;
    end else begin
      ack_sync  <= {ack_sync[0], ack_src};
      hold_meta <= held_src;
      hold_sync <= hold_meta;
      done_cpu  <= 0;
      if (request_cpu && ready_cpu) begin
        bundle_cpu <= {prepared_nesn_cpu, preparing_cpu, empty_cpu, bank_cpu, frame_cpu};
        request_toggle <= ~request_toggle;
        cpu_busy <= 1;
      end else if (cpu_busy && ack_sync[1] == request_toggle) begin
        done_cpu <= 1;
        failed_cpu <= answer_failed;
        sn_cpu <= answer_sn;
        nesn_cpu <= answer_nesn;
        cpu_busy <= 0;
      end
    end
  end
  integer bank;
  always @(posedge source_clk or negedge source_resetn) begin
    if (!source_resetn) begin
      request_sync <= 0;
      ack_src <= 0;
      active_src <= 0;
      start_src <= 0;
      frame_src <= 0;
      counter_src <= 0;
      preparing_src <= 0;
      empty_src <= 0;
      bank_src <= 0;
      answer_failed <= 0;
      answer_sn <= 0;
      answer_nesn <= 0;
      bank_id[0] <= 0;
      bank_id[1] <= 0;
      // Only an acknowledged empty candidate marks a bank as empty.
      // An unused bank must not win the first empty-frame selection.
      bank_empty <= 0;
      bank_nesn <= 0;
      bank_prepared <= 0;
      prepared_nesn_hold <= 0;
      held_src <= 0;
    end else begin
      held_src <= held;
      request_sync <= {request_sync[0], request_toggle};
      start_src <= 0;
      if (switch_src) begin
        for (bank = 0; bank < 2; bank = bank + 1) begin
          bank_id[bank] <= {48'd0, restored_meta[bank*19+3+:16]};
          {bank_empty[bank], bank_prepared[bank], bank_nesn[bank]} <= restored_meta[bank*19+:3];
        end
      end else if (reset_src) begin
        bank_prepared <= 0;
        bank_empty <= 0;
        bank_id[0] <= 0;
        bank_id[1] <= 0;
      end
      if (!active_src && request_sync[1] != ack_src) begin
        {prepared_nesn_hold, preparing_src, empty_src, bank_src, frame_src} <= bundle_cpu;
        active_src <= 1;
        start_src <= 1;
        answer_failed <= 0;
      end else if (active_src) begin
        if (start_src) begin
          answer_sn <= empty_src ? 1'b0 :
                        current_valid_src && current_id_src == frame_src ? current_sn_src :
                        lookahead_valid_src && lookahead_id_src == frame_src ? lookahead_sn_src :
                        reserve_sn_src;
          answer_nesn <= expected_nesn_src;
        end
        if (reserve_accept_src) begin
          counter_src <= reserve_counter_src;
          answer_sn   <= reserve_sn_src;
        end
        if (complete || !enabled) begin
          answer_failed <= failed || !enabled;
          ack_src <= request_sync[1];
          active_src <= 0;
          if (complete && !failed && enabled) begin
            bank_id[bank_src] <= frame_src;
            bank_empty[bank_src] <= empty_src;
            bank_prepared[bank_src] <= preparing_src;
            if (preparing_src) bank_nesn[bank_src] <= prepared_nesn_hold;
          end
        end
      end
    end
  end
endmodule
