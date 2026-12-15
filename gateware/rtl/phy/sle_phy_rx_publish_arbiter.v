// SPDX-License-Identifier: AGPL-3.0-only
// Arbitrate sealed lanes and revalidate the held winner against executor returns.
module sle_phy_rx_publish_arbiter #(
    parameter REPLY_ADMISSION = 0,
    parameter RX_RESERVATIONS = 0,
    parameter FRAME_LEASE = 0,
    parameter GROUP_AGGREGATE = 0,
    parameter GROUP_BITS = GROUP_AGGREGATE ? 16 : 192,
    parameter KEY_BITS = GROUP_AGGREGATE ? 48 : 128
) (
    input wire clk,
    input wire clear,
    input wire [3:0] full,
    // Lane g occupies [g*KEY_BITS+:KEY_BITS], segment above sync tag.
    input wire [4*KEY_BITS-1:0] lane_keys,
    input wire [3:0] group_closed,
    input wire [3:0] ev_body_ok,
    input wire [3:0] reply_publish_valid,
    input wire [199:0] reply_publish_allow,
    input wire [3:0] transport_publish_valid,
    input wire [23:0] transport_publish_allow,
    input wire [3:0] payload_hold,
    input wire frame_ready,
    output wire frame_valid,
    output reg [1:0] selected,
    output reg selected_valid,
    output wire [3:0] discard,
    output wire [3:0] consume,
    output reg [3:0] publish_pending,
    output reg [3:0] publish_allowed,
    output reg [4*GROUP_BITS-1:0] publish_group,
    output reg [GROUP_BITS-1:0] publish_retired_group,
    output wire arbitration_drained
);
  // The low byte contains four allow bits and four scope bits. All
  // returning lanes on this edge share the group in the remaining bits.
  wire [3:0] return_valid = GROUP_AGGREGATE ? transport_publish_valid : reply_publish_valid;
  wire [GROUP_BITS+7:0] verdict = GROUP_AGGREGATE ? transport_publish_allow : reply_publish_allow;

  // A body seal waits for its own executor verdict, including empty A2.
  // Results are retained with the sealed lane, not sampled from live ARM
  // state during arbitration. A reset/config/release discards pending work.
  reg [3:0] publish_scoped;
  reg publish_retired_valid;
  wire [3:0] group_retired;
  wire [3:0] candidates = REPLY_ADMISSION ?
        full & ~publish_pending & publish_allowed & group_closed & ~group_retired : full;
  assign discard = REPLY_ADMISSION ?
        full & ~publish_pending & (~publish_allowed | group_retired) : 4'b0;

  integer pub_lane;
  always @(posedge clk) begin
    if (clear) begin
      publish_pending <= 0;
      publish_allowed <= 0;
      publish_scoped <= 0;
      publish_group <= 0;
      publish_retired_valid <= 0;
      publish_retired_group <= 0;
    end else begin
      // Keep the exact executor group, not a distance from the winning
      // body or a live tracked mask. Late seals receive this same key
      // and are discarded too. Unarmed records never replace the key.
      if (REPLY_ADMISSION && frame_valid && frame_ready && publish_scoped[selected]) begin
        publish_retired_valid <= 1;
        publish_retired_group <= publish_group[selected*GROUP_BITS+:GROUP_BITS];
      end
      for (pub_lane = 0; pub_lane < 4; pub_lane = pub_lane + 1) begin
        if (return_valid[pub_lane] && (publish_pending[pub_lane] || full[pub_lane])) begin
          publish_pending[pub_lane] <= 0;
          publish_allowed[pub_lane] <= verdict[pub_lane];
          publish_scoped[pub_lane] <= verdict[pub_lane+4];
          publish_group[pub_lane*GROUP_BITS+:GROUP_BITS] <= verdict[GROUP_BITS+7:8];
        end
        // A new seal takes priority over a simultaneous old return.
        if (ev_body_ok[pub_lane]) begin
          publish_pending[pub_lane] <= 1;
          publish_allowed[pub_lane] <= 0;
        end
      end
    end
  end

  genvar g;
  generate
    for (g = 0; g < 4; g = g + 1) begin : lanes
      localparam [1:0] PHASE = g;
      assign group_retired[g] = publish_scoped[g] && publish_retired_valid &&
                publish_group[g*GROUP_BITS+:GROUP_BITS] == publish_retired_group;
      // A revoked bank under lease stays sealed until the reader returns it.
      wire held = FRAME_LEASE && payload_hold[g];
      assign consume[g] = (discard[g] && !held) ||
          (frame_ready && selected == PHASE && (frame_valid || (held && selected_valid)));
    end
  endgenerate

  function transport_less(input [47:0] a, b);
    transport_less = a[47:32] == b[47:32] ? $signed(a[31:0] - b[31:0]) < 0 :
        $signed(a[47:32] - b[47:32]) < 0;
  endfunction

  // Segment precedes sample: a backwards tag after a gap must not insert a
  // newer frame between the still-sealed phase duplicates of an older one.
  // Register pair winners to avoid a deep 128-bit comparison chain.
  wire [KEY_BITS-1:0] key0 = lane_keys[0*KEY_BITS+:KEY_BITS];
  wire [KEY_BITS-1:0] key1 = lane_keys[1*KEY_BITS+:KEY_BITS];
  wire [KEY_BITS-1:0] key2 = lane_keys[2*KEY_BITS+:KEY_BITS];
  wire [KEY_BITS-1:0] key3 = lane_keys[3*KEY_BITS+:KEY_BITS];
  wire lower_less = GROUP_AGGREGATE ? transport_less(key1, key0) : key1 < key0;
  wire upper_less = GROUP_AGGREGATE ? transport_less(key3, key2) : key3 < key2;
  wire lo_one = candidates[1] && (!candidates[0] || lower_less);
  wire hi_three = candidates[3] && (!candidates[2] || upper_less);
  wire lo_valid = candidates[0] || candidates[1];
  wire hi_valid = candidates[2] || candidates[3];
  reg pair_pending, winner_pending, winner_hi, lo_valid_reg, hi_valid_reg;
  reg [KEY_BITS-1:0] lo_key_reg, hi_key_reg;
  reg [1:0] lo_choice_reg, hi_choice_reg;
  reg lo_scoped_reg, hi_scoped_reg;
  reg [GROUP_BITS-1:0] lo_group_reg, hi_group_reg;

  // The caller separately accounts for the selected bank and pending returns.
  assign arbitration_drained = !pair_pending && !winner_pending;

  // RETAINED stops the second tournament compare before live identity/revoke
  // checks and queue write control. Chunk predicates bound the comparator
  // carry depth. The extra winner edge retains the same held pair bundle.
  function key_less;
    input [127:0] a, b;
    begin
      key_less = a[127:96] < b[127:96] ||
                (a[127:96] == b[127:96] && (a[95:64] < b[95:64] ||
                (a[95:64] == b[95:64] && (a[63:32] < b[63:32] ||
                (a[63:32] == b[63:32] && a[31:0] < b[31:0])))));
    end
  endfunction
  wire pair_less;
  generate
    if (GROUP_AGGREGATE) assign pair_less = transport_less(hi_key_reg, lo_key_reg);
    else assign pair_less = key_less(hi_key_reg, lo_key_reg);
  endgenerate
  wire next_hi = hi_valid_reg && (!lo_valid_reg || pair_less);
  wire direct_less = GROUP_AGGREGATE ? transport_less(
      hi_key_reg, lo_key_reg
  ) : hi_key_reg < lo_key_reg;
  wire use_hi = RX_RESERVATIONS ? winner_hi : hi_valid_reg && (!lo_valid_reg || direct_less);
  wire choice_valid = lo_valid || hi_valid;
  wire [1:0] choice = use_hi ? hi_choice_reg : lo_choice_reg;
  wire [KEY_BITS-1:0] choice_key = use_hi ? hi_key_reg : lo_key_reg;
  wire choice_scoped = use_hi ? hi_scoped_reg : lo_scoped_reg;
  wire [GROUP_BITS-1:0] choice_group = use_hi ? hi_group_reg : lo_group_reg;

  // Revalidate BOTH arbitration stages. A registered return may revoke a
  // candidate on the very edge that snapshots it. Also reject slot reuse or
  // an unarmed->scoped change, even when that lane is still full/allowed.
  // Pair registers remain held while selected_valid, so the same identity
  // check retires a selection which loses eligibility after installation.
  wire same_lane = full[choice] && lane_keys[choice*KEY_BITS+:KEY_BITS] == choice_key;
  wire stored_allow = !publish_pending[choice] && publish_allowed[choice] &&
      !group_retired[choice] && publish_scoped[choice] == choice_scoped &&
      (!choice_scoped || publish_group[choice*GROUP_BITS+:GROUP_BITS] == choice_group);
  wire returning_allow = verdict[choice] && verdict[choice+4] == choice_scoped &&
      (!choice_scoped || verdict[GROUP_BITS+7:8] == choice_group);
  wire choice_live = same_lane && (!REPLY_ADMISSION ||
      (stored_allow && (!return_valid[choice] || returning_allow)));

  // Snapshot both pairs together. With reservations, register the winning
  // pair for one more clock before installing the selected lane.
  always @(posedge clk) begin
    if (clear) begin
      pair_pending <= 0;
      winner_pending <= 0;
      winner_hi <= 0;
      lo_valid_reg <= 0;
      hi_valid_reg <= 0;
      lo_key_reg <= 0;
      hi_key_reg <= 0;
      lo_choice_reg <= 0;
      hi_choice_reg <= 0;
      lo_scoped_reg <= 0;
      hi_scoped_reg <= 0;
      lo_group_reg <= 0;
      hi_group_reg <= 0;
    end else if (!selected_valid) begin
      if (pair_pending) begin
        pair_pending <= 0;
        winner_pending <= RX_RESERVATIONS;
        winner_hi <= next_hi;
      end else if (winner_pending) winner_pending <= 0;
      else if (choice_valid) begin
        pair_pending <= 1;
        lo_valid_reg <= lo_valid;
        hi_valid_reg <= hi_valid;
        lo_key_reg <= lo_one ? key1 : key0;
        hi_key_reg <= hi_three ? key3 : key2;
        lo_choice_reg <= {1'b0, lo_one};
        hi_choice_reg <= {1'b1, hi_three};
        lo_scoped_reg <= publish_scoped[{1'b0, lo_one}];
        hi_scoped_reg <= publish_scoped[{1'b1, hi_three}];
        lo_group_reg <= publish_group[{1'b0, lo_one}*GROUP_BITS+:GROUP_BITS];
        hi_group_reg <= publish_group[{1'b1, hi_three}*GROUP_BITS+:GROUP_BITS];
      end
    end
  end

  // Eligibility gates visibility immediately, even while a lease keeps
  // selected_valid high to pin the reader's bank.
  assign frame_valid = selected_valid && !clear && choice_live;
  always @(posedge clk) begin
    if (clear) begin
      selected_valid <= 0;
      selected <= 0;
    end else if (selected_valid) begin
      if (frame_ready || (!choice_live && !(FRAME_LEASE && payload_hold[selected])))
        selected_valid <= 0;
    end else if (RX_RESERVATIONS ? winner_pending : pair_pending) begin
      selected <= choice;
      selected_valid <= choice_live && (!REPLY_ADMISSION || group_closed[choice]);
    end
  end
endmodule
