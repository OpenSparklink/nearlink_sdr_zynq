// SPDX-License-Identifier: AGPL-3.0-only
// The key lifecycle receives the last committed pair of counters for its
// selected slot. Its installed identity and key feed a purely combinational
// owner context; the held CDC registers remain in the lifecycle and owner.
module sle_io_sec_snapshots (
    input wire s_axi_aclk,
    input wire s_axi_aresetn,
    input wire event_formatted,
    input wire active_context_valid,
    input wire [2:0] active_slot,
    input wire [7:0] context_valid,
    input wire [79:0] final_counters_cpu,
    input wire sec_commit_valid,
    input wire commit_active,
    input wire [2:0] sec_commit_slot,
    input wire sec_revoke_all,
    input wire [2:0] sec_revoke_slot,
    output wire counters_ready,
    output wire counters_cleared,
    output wire [38:0] sec_commit_rx_counter,
    output wire [38:0] sec_commit_tx_counter,
    // Installed security incarnation.
    input wire protected_slot,
    input wire private_enabled,
    input wire [31:0] profile_gen,
    input wire [63:0] epoch,
    input wire [63:0] session,
    input wire [95:0] reference,
    input wire tx_direction,
    input wire rx_direction,
    input wire [38:0] tx_counter,
    input wire [38:0] rx_counter,
    input wire [63:0] rx_iv,
    input wire [127:0] rx_key,
    output wire [720:0] private_context
);
  // One event writes both directions. COMMIT is the only reader and
  // fetches one direction per clock while its slot is held stable.
  (* ram_style = "distributed" *) reg [38:0] rx_snapshots[0:7], tx_snapshots[0:7];
  reg [7:0] snapshot_valid, snapshot_dirty;
  reg [2:0] wipe_slot;
  wire store_snapshot = event_formatted && active_context_valid;
  wire [7:0] stale_snapshot = snapshot_dirty & ~(snapshot_valid & context_valid);
  wire wipe_snapshot = !store_snapshot && stale_snapshot[wipe_slot];
  wire [2:0] snapshot_address = store_snapshot ? active_slot : wipe_slot;
  always @(posedge s_axi_aclk) begin
    if (store_snapshot || wipe_snapshot) begin
      rx_snapshots[snapshot_address] <= store_snapshot ? final_counters_cpu[38:0] : 39'd0;
      tx_snapshots[snapshot_address] <= store_snapshot ? final_counters_cpu[78:40] : 39'd0;
    end
    if (!s_axi_aresetn) begin
      snapshot_valid <= 0;
      snapshot_dirty <= 8'hff;
      wipe_slot <= 0;
    end else begin
      snapshot_valid <= snapshot_valid & context_valid;
      if (!store_snapshot) wipe_slot <= wipe_slot + 1'b1;
      if (store_snapshot) begin
        snapshot_valid[active_slot] <= 1;
        snapshot_dirty[active_slot] <= 1;
      end else if (wipe_snapshot) snapshot_dirty[wipe_slot] <= 0;
    end
  end

  reg [1:0] counter_phase;
  reg [38:0] counter_word, saved_rx_counter;
  wire refreshing = store_snapshot && commit_active;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn || !sec_commit_valid || refreshing) begin
      counter_phase <= 0;
      counter_word <= 0;
      saved_rx_counter <= 0;
    end else if (counter_phase != 2) begin
      counter_word <= counter_phase == 0 ? rx_snapshots[sec_commit_slot] :
                                             tx_snapshots[sec_commit_slot];
      if (counter_phase == 1) saved_rx_counter <= counter_word;
      counter_phase <= counter_phase + 1'b1;
    end
  end
  wire have_snapshot = snapshot_valid[sec_commit_slot] && context_valid[sec_commit_slot];
  assign counters_ready = !refreshing && (!have_snapshot || counter_phase == 2);
  assign counters_cleared = sec_revoke_all ? snapshot_dirty == 0 : !snapshot_dirty[sec_revoke_slot];
  assign sec_commit_rx_counter = have_snapshot ? saved_rx_counter : 39'd0;
  assign sec_commit_tx_counter = have_snapshot ? counter_word : 39'd0;

  assign private_context = {
    protected_slot && private_enabled,
    profile_gen,
    epoch,
    session,
    reference,
    tx_direction,
    rx_direction,
    tx_counter,
    rx_counter,
    64'd0,
    rx_iv,
    128'd0,
    rx_key
  };
endmodule
