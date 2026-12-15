// SPDX-License-Identifier: AGPL-3.0-only
// Two private banks per connection: ciphertext followed by a big-endian 4-byte MIC.
// C is restricted to 1..2043. Packed metadata uses slot 0 in the low slice;
// bank_lengths and seal_length are ciphertext lengths (wire length is +4).
// The caller holds the SEC result until the seal handshake, then consumes it.
// A fault aborts and scrubs both banks; cancel/freeze/live loss do likewise.
// sec_abort is the caller's one-bit SEC cancellation for the active job; it
// aborts like a bad result. A result that disappears after use is also bad.
// Reset must be asserted for a clock edge; initialization scrubs all configured banks.
module sle_lmac_tx_wire_cache #(
    parameter RESIDENT_CACHE = 0,
    parameter integer ID_WIDTH = 256,
    parameter integer C = 251,
    parameter integer CONTEXT_COUNT = 1
) (
    input wire clk,
    reset,
    input wire cancel,
    freeze,
    live_valid,
    input wire [ID_WIDTH-1:0] live_context,
    input wire begin_valid,
    output wire begin_ready,
    input wire [ID_WIDTH-1:0] begin_id,
    begin_context,
    input wire [38:0] begin_counter,
    input wire [10:0] begin_length,
    output wire begin_slot,
    input wire sec_abort,
    input wire result_valid,
    input wire [1:0] result_status,
    input wire [ID_WIDTH-1:0] result_id,
    input wire [10:0] result_length,
    input wire [31:0] result_tag,
    input wire out_valid,
    output wire out_ready,
    input wire [7:0] out_data,
    input wire out_last,
    output wire seal_valid,
    input wire seal_ready,
    output wire seal_slot,
    output wire [ID_WIDTH-1:0] seal_id,
    seal_context,
    output wire [38:0] seal_counter,
    output wire [10:0] seal_length,
    output reg fault,
    input wire read_valid,
    output wire read_ready,
    input wire read_slot,
    input wire [ID_WIDTH-1:0] read_id,
    read_context,
    input wire [10:0] read_index,
    output wire read_out_valid,
    input wire read_out_ready,
    output wire [7:0] read_data,
    input wire retire_valid,
    output wire retire_ready,
    input wire retire_slot,
    input wire [ID_WIDTH-1:0] retire_id,
    retire_context,
    input wire access_settled,
    input wire [ID_WIDTH-1:0] current_id,
    lookahead_id,
    output wire current_present,
    lookahead_present,
    // Raw per-bank owner identity matches; meaningful only for a published bank.
    output wire [1:0] current_match,
    lookahead_match,
    output wire [1:0] bank_valid,
    // Published banks under reset only, without the live-context revocation;
    // for a caller that already revokes on its own same-edge live binding.
    output wire [1:0] bank_published,
    output wire [2*ID_WIDTH-1:0] bank_ids,
    output wire [21:0] bank_lengths,
    output wire [77:0] bank_counters,
    output wire idle,
    empty,
    input wire erase_write,
    input wire [(C > 251 ? 14 : 11):0] erase_address,
    input wire [103:0] candidate_meta,
    output wire [103:0] candidate_restore,
    input wire context_prefetch,
    input wire context_switch_valid,
    input wire context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_ready,
    output wire context_switch_accept,
    output wire [2:0] context_slot
);
  localparam [2:0] SCRUB = 0, IDLE = 1, WAIT_RESULT = 2, STREAM = 3, TAG = 4, SEAL = 5;
  reg [2:0] state;
  localparam BYTE_BITS = C > 251 ? 11 : 8;
  localparam BANK_WIDTH = 1 + $clog2(CONTEXT_COUNT);
  localparam ADDR_WIDTH = BYTE_BITS + BANK_WIDTH;
  // Keep the external erase cursor in logical bank/offset format. The
  // 1520-byte profile fits three 512-byte pages, including the four MIC bytes.
  localparam COMPACT = C > 251 && C + 4 <= 1536;
  localparam BANK_BYTES = COMPACT ? 1536 : 1 << BYTE_BITS;
  localparam MEM_BYTES = 2 * BANK_BYTES * CONTEXT_COUNT;
  function [ADDR_WIDTH-1:0] bank_base(input [BANK_WIDTH-1:0] bank);
    reg [ADDR_WIDTH-1:0] wide;
    begin
      wide = {{BYTE_BITS{1'b0}}, bank};
      bank_base = COMPACT ? (wide << 10) + (wide << 9) : (wide << BYTE_BITS);
    end
  endfunction
  // Depth decomposition avoids rounding 24 KiB up to eight 32K x 1 blocks.
  (* ram_style="block", ram_decomp="power" *) reg [7:0] mem[0:MEM_BYTES-1];
  reg [1:0] occupied, published;
  wire [ID_WIDTH-1:0] ids[0:1], contexts[0:1];
  wire [10:0] lengths[0:1];
  reg active_slot;
  reg [10:0] pos;
  wire [10:0] next_pos = pos + 1'b1;
  wire [10:0] active_length = lengths[active_slot];
  reg [31:0] tag_hold;
  reg [1:0] tag_pos;
  reg [ADDR_WIDTH-1:0] scrub_addr, scrub_end;
  reg scrub_slot, read_pending, read_pending_slot;
  assign idle  = state == IDLE && !read_pending;
  assign empty = idle && occupied == 0;
  reg [7:0] read_hold;

  wire [2:0] erase_slot = erase_address[BYTE_BITS+3:BYTE_BITS+1];
  wire erase = RESIDENT_CACHE && erase_write && erase_slot < CONTEXT_COUNT;
  wire erase_here = erase && erase_slot == context_slot;
  wire [BANK_WIDTH-1:0] erase_bank = erase_address >> BYTE_BITS;
  wire [BYTE_BITS-1:0] erase_offset = erase_address[BYTE_BITS-1:0];
  wire [ADDR_WIDTH-1:0] erase_addr = bank_base(erase_bank) + erase_offset;
  wire switch_request = CONTEXT_COUNT > 1 && context_switch_valid;
  wire [1:0] restored_valid;
  wire [BANK_WIDTH-1:0] first_bank = context_slot << 1;
  wire [BANK_WIDTH-1:0] write_bank = first_bank | active_slot;
  wire [BANK_WIDTH-1:0] read_bank = first_bank | read_slot;
  wire [BANK_WIDTH-1:0] retire_bank = first_bank | retire_slot;
  wire checking_binding;
  wire initializing;
  if (CONTEXT_COUNT > 1) begin : context_bank
    reg [2:0] selected;
    reg [1:0] saved_valid[0:CONTEXT_COUNT-1];
    reg bind_pending, reset_scrub;
    integer i;
    assign context_slot = selected;
    if (!RESIDENT_CACHE) assign restored_valid = saved_valid[context_switch_slot];
    assign checking_binding = bind_pending;
    assign initializing = reset_scrub;
    always @(posedge clk) begin
      if (reset) begin
        selected <= 0;
        bind_pending <= 0;
        reset_scrub <= 1;
        if (!RESIDENT_CACHE) for (i = 0; i < CONTEXT_COUNT; i = i + 1) saved_valid[i] <= 0;
      end else begin
        bind_pending <= context_switch_accept;
        if (reset_scrub && scrub_addr == MEM_BYTES - 1 && !cancel && !freeze && !erase)
          reset_scrub <= 0;
        if (context_switch_accept) begin
          if (!RESIDENT_CACHE) saved_valid[selected] <= published;
          selected <= context_switch_slot;
        end
      end
    end
  end else begin
    assign context_slot = 0;
    if (!RESIDENT_CACHE) assign restored_valid = 0;
    assign checking_binding = 0;
    assign initializing = 0;
  end
  // Live epoch convention: live_context changes only while live_valid is
  // low. Each bank's full-width live comparison is registered and only
  // live_valid revokes on the same edge. A free slot reads as matching: it
  // is filled only from a begin whose context was checked against the
  // (unchanged) live context one edge earlier.
  localparam LIVE_GROUPS = (ID_WIDTH + 7) / 8;
  (* keep="true" *) wire [LIVE_GROUPS-1:0] live_equal_0, live_equal_1;
  genvar lg;
  generate
    for (lg = 0; lg < LIVE_GROUPS; lg = lg + 1) begin : live_group
      localparam BITS = (ID_WIDTH - lg * 8 < 8) ? ID_WIDTH - lg * 8 : 8;
      assign live_equal_0[lg] = contexts[0][lg*8+:BITS] == live_context[lg*8+:BITS];
      assign live_equal_1[lg] = contexts[1][lg*8+:BITS] == live_context[lg*8+:BITS];
    end
  endgenerate
  wire [1:0] live_match = {&live_equal_1, &live_equal_0};
  reg  [1:0] live_match_q;
  always @(posedge clk)
    if (reset) live_match_q <= 2'b00;
    else live_match_q <= ~occupied | live_match;
  // After a switch the registered comparison still describes the outgoing
  // connection. Evaluate the incoming identity while offers are held back.
  wire live_loss_reg = |(occupied & (~live_match_q |{2{!live_valid}}));
  wire live_loss_check = |(occupied & (~live_match |{2{!live_valid}}));
  wire live_loss_state = checking_binding ? live_loss_check : live_loss_reg;
  // In RESIDENT_CACHE mode, sle_sec_tx_seal/sle_sec_queue_crypto already gate
  // context_switch_idle with !busy, !destroy, and retirement inhibit, which
  // guarantees cancel, sec_abort, begin_valid, and retire_valid are low without
  // threading witness/referenced into context_switch_ready.
  assign context_switch_ready = CONTEXT_COUNT > 1 && context_switch_idle && idle &&
        !reset && !freeze && !erase && !checking_binding && !live_loss_reg &&
        (RESIDENT_CACHE || (!cancel && !sec_abort && !begin_valid && !retire_valid)) &&
        !result_valid && !out_valid && !read_valid &&
        context_switch_slot < CONTEXT_COUNT && context_switch_slot != context_slot;
  assign context_switch_accept = switch_request && context_switch_ready;
  wire revocation = checking_binding || reset || cancel || freeze || !live_valid || live_loss_reg;
  // Result identity uses the same grouped compare against both slots, then
  // the active-slot select, instead of a mux-fed full-width carry chain.
  (* keep="true" *) wire [LIVE_GROUPS-1:0] result_equal_0, result_equal_1;
  generate
    for (lg = 0; lg < LIVE_GROUPS; lg = lg + 1) begin : result_group
      localparam BITS = (ID_WIDTH - lg * 8 < 8) ? ID_WIDTH - lg * 8 : 8;
      assign result_equal_0[lg] = ids[0][lg*8+:BITS] == result_id[lg*8+:BITS];
      assign result_equal_1[lg] = ids[1][lg*8+:BITS] == result_id[lg*8+:BITS];
    end
  endgenerate
  wire result_id_equal = active_slot ? &result_equal_1 : &result_equal_0;
  // Result identity/length are stable lease metadata and ids/lengths of the
  // active slot are fixed outside IDLE, so their check is registered. A
  // result is used only from its second valid edge in an active state, when
  // result_meta_ok describes the same lease; any lease change drops
  // result_valid for at least one edge. Status stays live.
  wire result_state = state == WAIT_RESULT || state == STREAM || state == TAG || state == SEAL;
  reg result_seen, result_meta_ok;
  wire result_ready_valid = result_valid && result_seen;
  wire result_bad = result_state &&
        (sec_abort || (result_seen && !result_valid) ||
         (result_ready_valid && (result_status != 0 || !result_meta_ok)));
  wire last_bad = state == STREAM && result_ready_valid && !result_bad && out_valid &&
        (out_last != (next_pos == active_length));
  wire enabled = !revocation && !result_bad && !last_bad;
  // A bad SEC result concerns only the active, unpublished slot and never
  // writes a published bank; it scrubs both banks and raises fault on the
  // next edge. Published-bank visibility therefore uses revocation alone,
  // keeping the SEC result cone off owner presence and joint commit.
  wire bank_enabled = !revocation;
  // In SEAL the result was fully checked while streaming. Its later status
  // can change only through live-context loss or SEC cancellation. The
  // one-bit terms (reset, cancel, freeze, live_valid, sec_abort) withdraw
  // the offer here on the same edge. The full live-context comparison is
  // not repeated in the offer: the owner accepts a seal only under its own
  // same-edge full live binding, which a published bank shares (reserve
  // context equals live context equals the owner context), and publication
  // needs that acceptance. Live loss still scrubs here on the next edge.
  wire seal_enabled = !reset && !cancel && !freeze && live_valid && !sec_abort;
  wire config_ok = C >= 1 && C <= 2043 && ID_WIDTH >= 1 && CONTEXT_COUNT >= 1 && CONTEXT_COUNT <= 8;
  // Compare immutable IDs before applying live revocation. Feeding masked
  // bank_ids back into the owner puts enabled ahead of a full-width compare.
  // These are same-edge witnesses, never registered permission bits.
  localparam ID_GROUPS = (ID_WIDTH + 7) / 8;
  (* keep="true" *) wire [ID_GROUPS-1:0] current_equal_0, current_equal_1;
  (* keep="true" *) wire [ID_GROUPS-1:0] lookahead_equal_0, lookahead_equal_1;
  genvar g;
  generate
    for (g = 0; g < ID_GROUPS; g = g + 1) begin : presence_group
      localparam BITS = (ID_WIDTH - g * 8 < 8) ? ID_WIDTH - g * 8 : 8;
      assign current_equal_0[g]   = ids[0][g*8+:BITS] == current_id[g*8+:BITS];
      assign current_equal_1[g]   = ids[1][g*8+:BITS] == current_id[g*8+:BITS];
      assign lookahead_equal_0[g] = ids[0][g*8+:BITS] == lookahead_id[g*8+:BITS];
      assign lookahead_equal_1[g] = ids[1][g*8+:BITS] == lookahead_id[g*8+:BITS];
    end
  endgenerate
  assign current_match = {&current_equal_1, &current_equal_0};
  assign lookahead_match = {&lookahead_equal_1, &lookahead_equal_0};
  assign current_present = bank_enabled && |(published & current_match);
  assign lookahead_present = bank_enabled && |(published & lookahead_match);
  wire [1:0] visible = published & {2{bank_enabled}};
  assign bank_valid = visible;
  assign bank_published = published & {2{!reset}};
  assign bank_ids = {
    visible[1] ? ids[1] : {ID_WIDTH{1'b0}}, visible[0] ? ids[0] : {ID_WIDTH{1'b0}}
  };
  assign bank_lengths = {visible[1] ? lengths[1] : 11'd0, visible[0] ? lengths[0] : 11'd0};
  // Compatibility outputs only. TX commit owns the published counters and
  // the sealer holds the sole pending reservation through acceptance.
  assign bank_counters = 78'd0;
  assign begin_slot = occupied[0];
  // result_bad/last_bad require a non-IDLE state, so IDLE-only handshakes use
  // revocation alone and keep the SEC result/output cone off owner admission.
  // Registered begin pre-check: the caller holds the begin request stable
  // for the edge before begin_valid (a held reservation), so its context,
  // length and uniqueness against the banks are compared one edge ahead.
  // Bank IDs and occupancy rise only on a begin, which leaves IDLE, so in
  // IDLE a one-edge-old result can only refuse (a just-freed slot).
  reg begin_checked;
  always @(posedge clk)
    if (reset || context_switch_accept || checking_binding) begin_checked <= 0;
    else
      begin_checked <= begin_context == live_context && begin_length != 0 && begin_length <=
                C && (!occupied[0] || begin_id != ids[0]) && (!occupied[1] || begin_id != ids[1]);
  assign begin_ready = !revocation && config_ok && state == IDLE && !retire_valid &&
        (!occupied[0] || !occupied[1]) && begin_checked;
  // STREAM starts one edge after the first good result, so its tag is locked.
  assign out_ready = enabled && state == STREAM && result_ready_valid && !result_bad;
  assign seal_valid = seal_enabled && state == SEAL;
  // Private descriptor metadata is meaningful only under seal_valid.
  // Do not put the live valid cone before the owner's wide identity checks;
  // public bank metadata and data bytes remain visibility-gated below.
  assign seal_slot = active_slot;
  assign seal_id = ids[active_slot];
  assign seal_context = contexts[active_slot];
  assign seal_counter = 39'd0;
  assign seal_length = active_length;
  assign read_out_valid = bank_enabled && read_pending;
  assign read_data = read_out_valid ? read_hold : 8'd0;
  assign retire_ready = !revocation && state == IDLE && access_settled &&
        published[retire_slot] && ids[retire_slot] == retire_id && contexts[retire_slot] ==
        retire_context && !(read_pending && read_pending_slot == retire_slot);
  assign read_ready = bank_enabled && state != SCRUB && !read_pending &&
        !(retire_valid && retire_ready && retire_slot == read_slot) && visible[read_slot] &&
        ids[read_slot] == read_id && contexts[read_slot] == read_context &&
        read_index < lengths[read_slot] + 11'd4;

  wire [7:0] tag_byte = tag_pos == 0 ? tag_hold[31:24] :
        tag_pos == 1 ? tag_hold[23:16] : tag_pos == 2 ? tag_hold[15:8] : tag_hold[7:0];

  // One write port shared by streaming, MIC append and actual scrub. The
  // registered read is held until accepted; writes never target a live bank.
  wire scrub_write = !reset && state == SCRUB && !cancel && !freeze;
  wire stream_write = enabled && state == STREAM && out_valid && out_ready;
  wire tag_write = enabled && state == TAG;
  wire write_en = scrub_write || stream_write || tag_write;
  wire [ADDR_WIDTH-1:0] write_addr = scrub_write ? scrub_addr :
      bank_base(write_bank) + pos[BYTE_BITS-1:0];
  wire [ADDR_WIDTH-1:0] read_addr = bank_base(read_bank) + read_index[BYTE_BITS-1:0];
  wire [7:0] write_data = scrub_write ? 8'd0 : tag_write ? tag_byte : out_data;
  always @(posedge clk) begin
    // Ignore padding in a logical erase so it cannot spill into the next bank.
    if (erase ? erase_offset < BANK_BYTES : write_en)
      mem[erase ? erase_addr : write_addr] <= erase ? 8'd0 : write_data;
    if ((CONTEXT_COUNT > 1 && reset) || erase_here) read_hold <= 0;
    else if (read_valid && read_ready) read_hold <= mem[read_addr];
  end

  always @(posedge clk) begin
    if (reset) begin
      result_seen <= 0;
      result_meta_ok <= 0;
    end else begin
      result_seen <= result_valid && result_state;
      result_meta_ok <= result_id_equal && result_length == active_length;
    end
  end

  always @(posedge clk) begin
    if (reset) begin
      state <= SCRUB;
      scrub_addr <= 0;
      scrub_end <= MEM_BYTES - 1;
      scrub_slot <= 0;
      occupied <= 0;
      published <= 0;
      read_pending <= 0;
      fault <= 0;
      active_slot <= 0;
      pos <= 0;
      tag_hold <= 0;
      tag_pos <= 0;
    end else begin
      fault <= 0;
      if (erase_here) begin
        occupied <= 0;
        published <= 0;
        read_pending <= 0;
        tag_hold <= 0;
      end else if (context_switch_accept) begin
        occupied  <= restored_valid;
        published <= restored_valid;
      end else if ((cancel || freeze || live_loss_state || result_bad || last_bad) && !initializing) begin
        state <= SCRUB;
        scrub_addr <= bank_base(first_bank);
        scrub_end <= bank_base(first_bank) + 2 * BANK_BYTES - 1;
        occupied <= 0;
        published <= 0;
        read_pending <= 0;
        tag_hold <= 0;
        if (result_bad || last_bad) fault <= 1;
      end else begin
        if (read_out_valid && read_out_ready) read_pending <= 0;
        if (read_valid && read_ready) begin
          read_pending <= 1;
          read_pending_slot <= read_slot;
        end
        case (state)
          SCRUB: begin
            if (cancel || freeze || erase) begin
              // External erase owns the write port. Count only actual scrub writes.
              scrub_addr <= scrub_addr;
            end else if (scrub_addr == scrub_end) begin
              state <= IDLE;
              occupied[scrub_slot] <= 0;
            end else scrub_addr <= scrub_addr + 1'b1;
          end
          IDLE: begin
            if (retire_valid && retire_ready) begin
              published[retire_slot] <= 0;
              state <= SCRUB;
              scrub_addr <= bank_base(retire_bank);
              scrub_end <= bank_base(retire_bank) + BANK_BYTES - 1;
              scrub_slot <= retire_slot;
            end else if (begin_valid && begin_ready) begin
              active_slot <= begin_slot;
              occupied[begin_slot] <= 1;
              pos <= 0;
              state <= WAIT_RESULT;
            end
          end
          WAIT_RESULT:
          if (result_ready_valid) begin
            tag_hold <= result_tag;
            state <= STREAM;
          end
          STREAM:
          if (out_valid && out_ready) begin
            pos <= next_pos;
            if (out_last) begin
              tag_pos <= 0;
              state   <= TAG;
            end
          end
          TAG: begin
            pos <= next_pos;
            if (tag_pos == 3) begin
              tag_hold <= 0;
              state <= SEAL;
            end else tag_pos <= tag_pos + 1'b1;
          end
          SEAL:
          if (seal_valid && seal_ready) begin
            published[active_slot] <= 1;
            state <= IDLE;
          end
          default: begin
            state <= SCRUB;
            scrub_addr <= bank_base(first_bank);
            scrub_end <= bank_base(first_bank) + 2 * BANK_BYTES - 1;
            occupied <= 0;
            published <= 0;
            read_pending <= 0;
            tag_hold <= 0;
            fault <= 1;
          end
        endcase
      end
    end
  end

  // An unoccupied bank's metadata is never observed (every use is under
  // occupied/published, or seal_valid for active_slot), so it follows the
  // begin bus and acceptance only sets occupied: the wide enables are the
  // registered occupancy, not same-edge owner admission.
  localparam META_BITS = 2 * ID_WIDTH + 11;
  wire [2*META_BITS-1:0] cache_record, restored_record;
  if (RESIDENT_CACHE) begin : candidate_directory
    (* ram_style="block" *) reg [105+2*META_BITS:0] rows[0:CONTEXT_COUNT-1];
    reg [105+2*META_BITS:0] incoming;
    reg [CONTEXT_COUNT-1:0] initialized;
    reg target_valid;
    reg [2:0] prefetched_slot;
    // The first CONTEXT_COUNT physical scrub writes clear all directory rows.
    wire clear_row = erase || (scrub_write && initializing && scrub_addr < CONTEXT_COUNT);
    wire save_row = context_prefetch && !reset && !clear_row;
    wire [2:0] write_slot = erase ? erase_slot :
        clear_row ? scrub_addr[2:0] : context_slot;
    always @(posedge clk) begin
      if (clear_row || save_row)
        rows[write_slot] <= clear_row ? 0 : {published, candidate_meta, cache_record};
      if (save_row) incoming <= rows[context_switch_slot];
    end
    always @(posedge clk) begin
      if (reset) target_valid <= 0;
      else if (clear_row && write_slot == prefetched_slot) target_valid <= 0;
      else if (save_row) begin
        target_valid <= initialized[context_switch_slot];
        prefetched_slot <= context_switch_slot;
      end
      if (reset) initialized <= 0;
      else if (clear_row) initialized[write_slot] <= 0;
      else if (save_row) initialized[context_slot] <= 1;
    end
    // Only the published flags and external descriptor need the empty-row
    // mask. Active record writes keep their own enable.
    assign restored_valid = target_valid ? incoming[105+2*META_BITS:104+2*META_BITS] : 0;
    assign candidate_restore = target_valid ? incoming[103+2*META_BITS:2*META_BITS] : 0;
    assign restored_record = incoming[2*META_BITS-1:0];
  end else assign {candidate_restore, restored_record} = 0;
  for (genvar slot = 0; slot < 2; slot = slot + 1) begin : metadata
    if (RESIDENT_CACHE) begin : active_metadata
      reg [META_BITS-1:0] record;
      assign cache_record[slot*META_BITS+:META_BITS] = record;
      assign {ids[slot], contexts[slot], lengths[slot]} = record;
      always @(posedge clk)
        if (erase_here) record <= 0;
        else if (context_switch_accept) record <= restored_record[slot*META_BITS+:META_BITS];
        else if (begin_slot == slot && !occupied[slot])
          record <= {begin_id, begin_context, begin_length};
    end else if (CONTEXT_COUNT > 1) begin : multi_context
      reg [META_BITS-1:0] record[0:CONTEXT_COUNT-1];
      assign {ids[slot], contexts[slot], lengths[slot]} = record[context_slot];
      always @(posedge clk)
        if (begin_slot == slot && !occupied[slot])
          record[context_slot] <= {begin_id, begin_context, begin_length};
    end else begin : single_context
      reg [META_BITS-1:0] record;
      assign {ids[slot], contexts[slot], lengths[slot]} = record;
      always @(posedge clk)
        if (begin_slot == slot && !occupied[slot])
          record <= {begin_id, begin_context, begin_length};
    end
  end
endmodule
