// SPDX-License-Identifier: AGPL-3.0-only
// Only the SEC subsystem commits a derived key. A context switch exchanges the
// active CCM registers with a resident slot. Revocation waits for datapath idle,
// the active word scrub and the private RAM wipe before releasing ownership.
module sle_io_security #(
    parameter integer CONNECTION_WIDTH = 64
) (
    input wire clk,
    resetn,
    input wire bound,
    input wire [63:0] session_id,
    epoch,
    input wire context_valid,
    input wire [CONNECTION_WIDTH-1:0] context_connection_id,
    input wire [31:0] profile_gen,
    input wire commit_valid,
    output wire commit_ready,
    input wire [2:0] commit_slot,
    input wire [127:0] commit_key,
    input wire [63:0] commit_iv,
    input wire [63:0] commit_handle,
    input wire [CONNECTION_WIDTH-1:0] commit_connection,
    input wire [38:0] commit_rx_counter,
    commit_tx_counter,
    input wire commit_tx_direction,
    input wire quiesce,
    destroy,
    datapath_idle,
    output wire revoke_pending,
    output reg clear_done,
    output reg installed,
    output wire enabled,
    output reg [95:0] security_ref,
    output reg [127:0] rx_key,
    output wire [127:0] tx_key,
    output reg [63:0] rx_iv,
    output wire [63:0] tx_iv,
    output reg [38:0] initial_rx_counter,
    initial_tx_counter,
    output reg rx_direction,
    tx_direction,
    input wire [2:0] erase_target,
    input wire erase_slot,
    output wire [2:0] selected_slot,
    output wire bank_busy,
    input wire context_switch_valid,
    input wire context_switch_idle,
    input wire [2:0] context_switch_slot,
    output wire context_switch_ready
);

  localparam integer CONTEXT_COUNT = 8;
  localparam IDLE = 2'd0, ERASE = 2'd1, CLEARED = 2'd2;
  reg [1:0] state;
  reg [5:0] erase_index;
  reg clearing, connection_used;
  reg erase_pending, erase_all;
  reg [2:0] erase_slot_pending;
  reg [63:0] held_session, held_epoch;
  reg [CONNECTION_WIDTH-1:0] held_connection, used_connection;
  reg [31:0] held_profile;
  assign tx_key = rx_key;
  assign tx_iv  = rx_iv;
  wire binding_ok = bound && session_id == held_session && epoch == held_epoch &&
                    profile_gen == held_profile &&
                    (context_valid ? context_connection_id == held_connection : held_connection == 0);
  wire erase_request = erase_slot;
  wire local_erase = erase_request && erase_target == selected_slot;
  wire loading_slot;
  wire [4:0] load_index;
  wire [31:0] load_word;
  wire binding_lost = installed && (!bound || (!loading_slot && !binding_ok));
  wire revoking = local_erase || destroy || clearing || binding_lost;
  assign revoke_pending = revoking;
  assign enabled = resetn && installed && binding_ok && !loading_slot && !quiesce && !revoking;
  wire direct_accept = commit_valid && commit_ready;
  wire direct_active = direct_accept && commit_slot == selected_slot;
  wire [95:0] commit_ref = {profile_gen, commit_handle};
  wire restored_used;
  wire load_slot_word;
  wire switching = context_switch_valid && context_switch_ready;
  wire wipe_requested = destroy || erase_request;
  // The active registers supply the CCM datapath throughout the outgoing epoch.
  // One word per cycle is saved while the synchronous read fetches the new slot.
  (* ram_style="block" *) reg [31:0] records[0:32*CONTEXT_COUNT-1];
  reg [2:0] selected, target;
  reg [4:0] index;
  reg copying, commit, wiping, all_slots;
  reg direct_writing;
  reg [CONTEXT_COUNT-1:0] direct_installed;
  reg [7:0] wipe_addr;
  reg [31:0] read_word;
  reg [4:0] read_index;
  reg read_valid;
  assign loading_slot = copying || read_valid || commit;
  assign load_slot_word = read_valid && !wipe_requested && !erase_pending && !clearing && bound;
  assign load_index = read_index;
  reg [CONTEXT_COUNT-1:0] initialized;
  assign load_word = initialized[target] || load_index == 22 || load_index == 23 ? read_word : 32'd0;
  reg [CONTEXT_COUNT-1:0] used;
  reg [2:0] wipe_owner;
  assign restored_used = used[target];
  assign bank_busy = erase_pending || wiping || copying || read_valid || commit || direct_writing;
  assign selected_slot = selected;
  assign context_switch_ready = commit && !wipe_requested && !erase_pending;
  wire start = context_switch_valid && context_switch_idle && !bank_busy &&
      context_switch_slot != selected && state == IDLE && !revoking && !commit_valid;
  wire direct_allowed = commit_valid && bound && !revoking && !quiesce &&
      datapath_idle && state == IDLE && !copying && !read_valid && !commit && !wiping &&
      !direct_installed[commit_slot] && !wipe_requested && !erase_pending;
  wire direct_write = direct_writing && direct_allowed;
  assign commit_ready = direct_allowed && (commit_slot == selected ?
      !installed : direct_writing && index == 24);
  wire [7:0] address = wiping ? wipe_addr : {direct_write ? commit_slot : selected, index};
  // Keep both 64-bit fields in the RAM layout, including the generation
  // retained on erase. The transport only supplies 16 connection bits.
  wire [63:0] commit_id = {{(64 - CONNECTION_WIDTH) {1'b0}}, commit_connection};
  wire [63:0] held_id = {{(64 - CONNECTION_WIDTH) {1'b0}}, held_connection};
  wire [63:0] used_id = {{(64 - CONNECTION_WIDTH) {1'b0}}, used_connection};
  wire [63:0] next_held_id = load_index[0] ? {load_word, held_id[31:0]} :
                                             {held_id[63:32], load_word};
  wire [63:0] next_used_id = load_index[0] ? {load_word, used_id[31:0]} :
                                             {used_id[63:32], load_word};
  // Direct install and context exchange share the word counter and decoder.
  // Both paths use the same record layout and single 32-bit RAM write port.
  reg [31:0] write_word;
  always @* begin
    case (index)
      0: write_word = direct_writing ? commit_key[31:0] : rx_key[31:0];
      1: write_word = direct_writing ? commit_key[63:32] : rx_key[63:32];
      2: write_word = direct_writing ? commit_key[95:64] : rx_key[95:64];
      3: write_word = direct_writing ? commit_key[127:96] : rx_key[127:96];
      8: write_word = direct_writing ? commit_iv[31:0] : rx_iv[31:0];
      9: write_word = direct_writing ? commit_iv[63:32] : rx_iv[63:32];
      12: write_word = direct_writing ? commit_rx_counter[31:0] : initial_rx_counter[31:0];
      13:
      write_word = {25'd0, direct_writing ? commit_rx_counter[38:32] : initial_rx_counter[38:32]};
      14: write_word = direct_writing ? commit_tx_counter[31:0] : initial_tx_counter[31:0];
      15:
      write_word = {25'd0, direct_writing ? commit_tx_counter[38:32] : initial_tx_counter[38:32]};
      16: write_word = direct_writing ? commit_handle[31:0] : security_ref[31:0];
      17: write_word = direct_writing ? commit_handle[63:32] : security_ref[63:32];
      18: write_word = direct_writing ? profile_gen : security_ref[95:64];
      19: write_word = direct_writing ? profile_gen : held_profile;
      20: write_word = direct_writing ? commit_id[31:0] : held_id[31:0];
      21: write_word = direct_writing ? commit_id[63:32] : held_id[63:32];
      22: write_word = direct_writing ? commit_id[31:0] : used_id[31:0];
      23: write_word = direct_writing ? commit_id[63:32] : used_id[63:32];
      24:
      write_word = {
        28'd0,
        direct_writing ? {commit_tx_direction, !commit_tx_direction, 2'b11} :
                           {tx_direction, rx_direction, connection_used, installed}
      };
      default: write_word = 0;
    endcase
  end
  wire wipe_write = wiping && (!(wipe_addr[4:1] == 11 && used[wipe_addr[7:5]]) ||
                              wipe_addr[7:5] == wipe_owner);
  wire [31:0] wipe_word = wipe_addr[4:0] == 24 ? {30'd0, used[wipe_addr[7:5]], 1'b0} :
      wipe_addr[4:1] == 11 && used[wipe_addr[7:5]] ? used_id[32*wipe_addr[0]+:32] : 0;
  always @(posedge clk) begin
    if (direct_write || copying || wipe_write) records[address] <= wiping ? wipe_word : write_word;
    if (copying) read_word <= records[{target, index}];
    else read_word <= 0;
  end
  always @(posedge clk) begin
    if (!resetn) begin
      selected <= 0;
      target <= 0;
      initialized <= 0;
      used <= 0;
      wipe_owner <= 0;
      direct_writing <= 0;
      direct_installed <= 0;
      copying <= 0;
      read_valid <= 0;
      commit <= 0;
      wiping <= 1;
      all_slots <= 1;
      erase_pending <= 0;
      erase_all <= 0;
      erase_slot_pending <= 0;
      wipe_addr <= 0;
      index <= 0;
    end else begin
      // Block admission on the request edge and use the registered scope
      // for metadata invalidation and the actual RAM wipe.
      erase_pending <= wipe_requested;
      if (wipe_requested) begin
        erase_all <= destroy;
        erase_slot_pending <= erase_target;
      end
      if (direct_allowed && commit_slot != selected && !direct_writing) begin
        direct_writing <= 1;
        index <= 0;
        initialized[commit_slot] <= 0;
      end else if (direct_writing) begin
        if (!direct_allowed || direct_accept) direct_writing <= 0;
        else index <= index + 1'b1;
      end
      if (direct_accept) begin
        direct_installed[commit_slot] <= 1;
        used[commit_slot] <= 1;
        if (commit_slot != selected) initialized[commit_slot] <= 1;
      end
      read_valid <= copying && !wipe_requested;
      read_index <= index;
      if (wipe_requested) begin
        copying <= 0;
        commit  <= 0;
      end
      if (erase_pending) begin
        wiping <= 1;
        wipe_owner <= selected;
        all_slots <= erase_all;
        wipe_addr <= erase_all ? 0 : {erase_slot_pending, 5'd0};
        if (erase_all) begin
          initialized <= 0;
          direct_installed <= 0;
          selected <= 0;
        end else begin
          initialized[erase_slot_pending] <= 0;
          direct_installed[erase_slot_pending] <= 0;
        end
      end else if (!wipe_requested) begin
        if (wiping) begin
          if (all_slots ? wipe_addr == 32 * CONTEXT_COUNT - 1 : &wipe_addr[4:0]) wiping <= 0;
          else wipe_addr <= wipe_addr + 1'b1;
        end else if (start) begin
          copying <= 1;
          target  <= context_switch_slot;
          index   <= 0;
        end else if (copying) begin
          index <= index + 1'b1;
          if (&index) begin
            copying <= 0;
            initialized[selected] <= 1;
          end
        end else if (read_valid) commit <= 1;
        else if (commit) begin
          if (switching) selected <= target;
          commit <= 0;
        end
      end
    end
  end

  // Keep the established word-wise active-key erasure and its drain timing.
  wire [5:0] bank_index = erase_index >= 18 ? erase_index + 6'd2 : erase_index;
  always @(posedge clk) begin
    if (!resetn) begin
      state <= IDLE;
      erase_index <= 0;
      clearing <= 0;
      installed <= 0;
      clear_done <= 0;
      security_ref <= 0;
      held_session <= 0;
      held_epoch <= 0;
      held_profile <= 0;
      held_connection <= 0;
      used_connection <= 0;
      connection_used <= 0;
      rx_key <= 0;
      rx_iv <= 0;
      initial_rx_counter <= 0;
      initial_tx_counter <= 0;
      rx_direction <= 0;
      tx_direction <= 0;
    end else begin
      clear_done <= 0;
      if (direct_active) begin
        held_session <= session_id;
        held_epoch <= epoch;
        held_profile <= profile_gen;
        held_connection <= commit_connection;
        used_connection <= commit_connection;
        connection_used <= 1;
        installed <= 1;
        security_ref <= commit_ref;
        rx_key <= commit_key;
        rx_iv <= commit_iv;
        initial_rx_counter <= commit_rx_counter;
        initial_tx_counter <= commit_tx_counter;
        rx_direction <= !commit_tx_direction;
        tx_direction <= commit_tx_direction;
      end
      // Each outgoing word is written before that part of the CPU shadow is
      // overwritten. The source binding is held separately through the mailbox ACK.
      if (load_slot_word) begin
        case (load_index)
          0, 1, 2, 3: rx_key[32*load_index[1:0]+:32] <= load_word;
          8, 9: rx_iv[32*load_index[0]+:32] <= load_word;
          12: initial_rx_counter[31:0] <= load_word;
          13: initial_rx_counter[38:32] <= load_word[6:0];
          14: initial_tx_counter[31:0] <= load_word;
          15: initial_tx_counter[38:32] <= load_word[6:0];
          16, 17, 18: security_ref[32*load_index[1:0]+:32] <= load_word;
          19: held_profile <= load_word;
          20, 21: held_connection <= next_held_id[CONNECTION_WIDTH-1:0];
          22, 23: used_connection <= next_used_id[CONNECTION_WIDTH-1:0];
          24: begin
            installed <= load_word[0];
            rx_direction <= load_word[2];
            tx_direction <= load_word[3];
            held_session <= session_id;
            held_epoch <= epoch;
          end
          default: ;
        endcase
      end
      if (switching) connection_used <= restored_used;
      if (state == ERASE && datapath_idle) begin
        case (bank_index)
          10:      security_ref[31:0] <= 0;
          11:      security_ref[63:32] <= 0;
          12:      security_ref[95:64] <= 0;
          20:      rx_key[127:96] <= 0;
          21:      rx_key[95:64] <= 0;
          22:      rx_key[63:32] <= 0;
          23:      rx_key[31:0] <= 0;
          28:      rx_iv[63:32] <= 0;
          29:      rx_iv[31:0] <= 0;
          32:      initial_rx_counter[31:0] <= 0;
          33:      initial_rx_counter[38:32] <= 0;
          34:      initial_tx_counter[31:0] <= 0;
          35:      initial_tx_counter[38:32] <= 0;
          36: begin
            rx_direction <= 0;
            tx_direction <= 0;
          end
          default: ;
        endcase
        if (erase_index == 34) state <= CLEARED;
        else erase_index <= erase_index + 1'b1;
      end
      if (local_erase || destroy || binding_lost) clearing <= 1;
      if (clearing && state == IDLE) begin
        state <= ERASE;
        erase_index <= 10;
      end
      if (state == CLEARED && !bank_busy && !wipe_requested && datapath_idle) begin
        state <= IDLE;
        clearing <= 0;
        installed <= 0;
        clear_done <= 1;
      end
    end
  end
endmodule
