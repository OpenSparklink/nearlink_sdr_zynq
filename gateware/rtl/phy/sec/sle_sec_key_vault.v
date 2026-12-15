// SPDX-License-Identifier: AGPL-3.0-only
// Separate secret and public word ports in the security clock domain.
// Binding metadata can fence a slot without reading either RAM.
module sle_sec_key_vault #(
    parameter SHARED_GENERATION = 0
) (
    input wire clk,
    input wire resetn,
    input wire [2:0] slot,
    input wire [7:0] slot_bound,
    input wire [511:0] slot_binding,
    output reg [7:0] binding_lost,
    output wire [7:0] binding_invalid,
    output reg [7:0] slot_revoking,
    output wire [63:0] handle,
    output wire handle_allocated,
    output wire [63:0] current_binding,
    output wire binding_reused,
    output wire peer_key_valid,
    output wire dhkey_valid,
    output wire ltk_valid,
    output wire peer_verified,
    output wire sk_valid,
    input wire allocate,
    set_peer_key,
    input wire [63:0] new_handle,
    input wire set_dhkey,
    input wire set_ltk,
    input wire verify_peer,
    input wire set_sk,
    input wire [6:0] word_index,
    input wire word_read,
    input wire word_write,
    input wire [31:0] write_data,
    output reg [31:0] read_data,
    input wire [4:0] public_index,
    input wire public_read,
    input wire public_write,
    input wire [31:0] public_write_data,
    output reg [31:0] public_data,
    input wire clear_read,
    input wire scrub_req,
    input wire scrub_all,
    input wire [2:0] scrub_slot,
    output reg scrub_busy,
    output reg scrub_done
);
  // 128 words per slot. DHKey[0:7], MacKey[8:11], LTK[12:15],
  // Reserved[16:21], P-256 priv[22:29], pairing context[32:42].
  // Local and peer P-256 public keys occupy a separate 32-word bank per slot.
  localparam SLOT_BITS = 7;
  localparam ADDRESS_BITS = SLOT_BITS + 3;
  (* ram_style = "block" *) reg [31:0] secret_words[0:(1<<ADDRESS_BITS)-1];
  (* ram_style = "block" *) reg [31:0] public_words[0:255];
  reg [ADDRESS_BITS-1:0] scrub_address;
  reg scrub_whole;
  wire [2:0] scrub_owner = scrub_address[ADDRESS_BITS-1:SLOT_BITS];
  wire [ADDRESS_BITS-1:0] address = scrub_busy ? scrub_address : {slot, word_index[SLOT_BITS-1:0]};
  wire last_word = (&scrub_address[SLOT_BITS-1:0]) && (!scrub_whole || (&scrub_owner));
  // Scrub the XY bank alongside secret words 64:95 in every selected slot.
  wire scrub_public = scrub_busy && scrub_address[6:5] == 2'b10;
  wire [7:0] public_address = scrub_busy ? {scrub_owner, scrub_address[4:0]} : {slot, public_index};

  always @(posedge clk) begin
    if (resetn && (scrub_busy || word_write))
      secret_words[address] <= scrub_busy ? 32'b0 : write_data;
    if (!resetn || clear_read || scrub_busy || scrub_req) read_data <= 0;
    else if (word_read && !word_write) read_data <= secret_words[address];
  end

  always @(posedge clk) begin
    if (resetn && (scrub_public || (!scrub_busy && public_write)))
      public_words[public_address] <= scrub_busy ? 32'b0 : public_write_data;
    if (!resetn || clear_read || scrub_busy || scrub_req) public_data <= 0;
    else if (public_read && !public_write) public_data <= public_words[public_address];
  end

  // Handles use a single-address LUT RAM. Allocation is cleared at scrub
  // request; the physical handle is overwritten with the first secret word.
  (* ram_style = "distributed" *) reg [63:0] handle_id[0:7];
  wire [2:0] handle_address = scrub_busy ? scrub_owner : slot;
  wire scrub_handle = scrub_busy && scrub_address[SLOT_BITS-1:0] == 0;
  always @(posedge clk)
    if (resetn && (scrub_handle || (!scrub_busy && !scrub_req && allocate)))
      handle_id[handle_address] <= scrub_handle ? 64'b0 : new_handle;

  // Transport supplies one monotonic, saturating session generation. Once the
  // first slot in a new generation allocates, older tombstones cannot recur.
  reg [47:0] saved_generation;
  wire generation_matches = saved_generation == slot_binding[63:16];
  wire save_binding = resetn && allocate && !scrub_busy && !scrub_req;
  always @(posedge clk)
    if (!resetn) saved_generation <= 0;
    else if (save_binding) saved_generation <= slot_binding[63:16];
  wire [127:0] connections;
  reg [7:0] has_binding;
  reg [7:0] has_dhkey, has_ltk, has_verified_peer, has_sk, has_peer;
  reg  [7:0] allocated;
  wire [7:0] selected_binding_match;
  genvar i;
  generate
    for (i = 0; i < 8; i = i + 1) begin : binding_check
      wire [63:0] live_id = slot_binding[i*64+:64];
      assign connections[i*16+:16] = live_id[15:0];
      wire binding_match;
      if (SHARED_GENERATION) begin : shared_scope
        reg [15:0] saved_connection;
        always @(posedge clk) if (save_binding && slot == i) saved_connection <= live_id[15:0];
        assign binding_match = has_binding[i] && generation_matches &&
            saved_connection == live_id[15:0];
      end else begin : individual_scope
        reg [63:0] saved_id;
        always @(posedge clk) if (save_binding && slot == i) saved_id <= live_id;
        assign binding_match = saved_id == live_id;
      end
      assign binding_invalid[i] = allocated[i] && (!slot_bound[i] || !binding_match);
      wire allocate_slot = allocate && !scrub_busy && !scrub_req && slot == i;
      assign selected_binding_match[i] = slot == i && has_binding[i] && binding_match;

      // Persist a sampled loss until scrub, even if the authority is restored.
      always @(posedge clk)
        if (!resetn || !allocated[i]) binding_lost[i] <= 0;
        else if (binding_invalid[i]) binding_lost[i] <= 1;

      always @(posedge clk) begin
        if (!resetn) has_binding[i] <= 0;
        else if (allocate_slot) has_binding[i] <= 1;
        else if (SHARED_GENERATION && save_binding && !generation_matches) has_binding[i] <= 0;
      end
    end
  endgenerate

  assign handle = handle_id[handle_address];
  assign handle_allocated = allocated[slot];
  assign current_binding = SHARED_GENERATION ? {slot_binding[63:16], connections[{slot, 4'b0}+:16]} :
      slot_binding[{slot, 6'b0}+:64];
  // The last binding survives erasure as a tombstone. Data-plane ownership
  // also prevents reusing a connection incarnation through another slot.
  assign binding_reused = |selected_binding_match;
  assign peer_key_valid = has_peer[slot];
  assign dhkey_valid = has_dhkey[slot];
  assign ltk_valid = has_ltk[slot];
  assign peer_verified = has_verified_peer[slot];
  assign sk_valid = has_sk[slot];

  always @(posedge clk) begin
    scrub_done <= 0;
    if (!resetn) begin
      scrub_busy <= 0;
      scrub_whole <= 0;
      scrub_address <= 0;
      slot_revoking <= 8'hff;
      allocated <= 0;
      has_peer <= 0;
      has_dhkey <= 0;
      has_ltk <= 0;
      has_verified_peer <= 0;
      has_sk <= 0;
    end else if (scrub_busy) begin
      if (last_word) begin
        scrub_busy <= 0;
        scrub_done <= 1;
        if (scrub_whole) slot_revoking <= 0;
        else slot_revoking[scrub_owner] <= 0;
      end else scrub_address <= scrub_address + 1'b1;
    end else if (scrub_req) begin
      scrub_busy <= 1;
      scrub_whole <= scrub_all;
      scrub_address <= scrub_all ? {ADDRESS_BITS{1'b0}} : {scrub_slot, {SLOT_BITS{1'b0}}};
      if (scrub_all) begin
        slot_revoking <= 8'hff;
        allocated <= 0;
        has_peer <= 0;
        has_dhkey <= 0;
        has_ltk <= 0;
        has_verified_peer <= 0;
        has_sk <= 0;
      end else begin
        slot_revoking[scrub_slot] <= 1;
        allocated[scrub_slot] <= 0;
        has_peer[scrub_slot] <= 0;
        has_dhkey[scrub_slot] <= 0;
        has_ltk[scrub_slot] <= 0;
        has_verified_peer[scrub_slot] <= 0;
        has_sk[scrub_slot] <= 0;
      end
    end else if (allocate) begin
      allocated[slot] <= 1;
    end else begin
      if (set_peer_key) has_peer[slot] <= 1;
      if (set_dhkey) has_dhkey[slot] <= 1;
      if (set_ltk) begin
        has_dhkey[slot] <= 0;
        has_ltk[slot]   <= 1;
      end
      if (verify_peer) has_verified_peer[slot] <= 1;
      if (set_sk) has_sk[slot] <= 1;
    end
  end
endmodule
