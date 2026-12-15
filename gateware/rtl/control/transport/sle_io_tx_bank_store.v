// SPDX-License-Identifier: AGPL-3.0-only
// CPU-domain TX candidates. The directory saves both banks together; the
// payload mirror permits re-preparation without consuming a new CCM counter.
// The transport supplies edge enables, never a second copy of the command FSM.
module sle_io_tx_bank_store #(
    parameter integer RESIDENT = 0,
    parameter integer CONTEXT_COUNT = 8,
    parameter integer SECURITY_ENABLED = 0,
    parameter integer LONG_TX = 0
) (
    input wire s_axi_aclk,
    input wire s_axi_aresetn,
    input wire bound,
    input wire stop_config_clear,
    input wire session_destroy,
    input wire [2:0] active_slot,
    input wire [2:0] target,
    input wire [7:0] active_slot_onehot,
    input wire save_frames,
    input wire restore_frames,
    input wire security_revoke,
    input wire [2:0] erase_target,
    output reg mirror_wiping,
    // Global and slot-specific invalidation.
    input wire cancel_tx,
    input wire invalidate_phy,
    input wire clear_config,
    input wire clear_candidates,
    input wire clear_session,
    input wire sec_slot_issue,
    input wire revoke_context,
    input wire [2:0] sec_slot_clear_target,
    input wire [2:0] context_slot,
    // Accepted command and immutable candidate metadata.
    input wire write_frame,
    input wire release_frame,
    input wire release_bank,
    input wire [3:0] flags,
    input wire [15:0] staged_tag,
    input wire [10:0] staged_length,
    input wire [10:0] mic_length,
    input wire [19:0] staged_info,
    input wire staged_secure,
    input wire extended,
    input wire [31:0] generation,
    input wire [1:0] tx_held,
    output reg [1:0] frame_valid,
    output wire [31:0] tags,
    output wire generation_mismatch,
    output wire long_resident,
    output wire held_security_start,
    // Byte stream and waveform preparation.
    input wire load_bank,
    input wire loading_event,
    input wire event_whitening,
    input wire tx_lmac_mode,
    input wire [6:0] tx_seed,
    input wire [10:0] byte_index,
    input wire [31:0] staging_q,
    input wire [7:0] sec_read_data,
    input wire update_seed,
    input wire capture_offer,
    input wire offer_sn,
    input wire offer_nesn,
    input wire capture_cipher,
    input wire start_load,
    input wire send_byte,
    input wire bank_prepared,
    input wire owner_prepared,
    output wire reload_needed,
    output wire secure_offer,
    output wire connected,
    output wire empty_frame,
    output wire crc32,
    output wire prepared_nesn,
    output wire [10:0] plain_length,
    output wire [10:0] length,
    output wire [31:0] load_generation,
    output wire [6:0] load_seed,
    output wire [19:0] tx_info,
    output wire [7:0] payload_byte
);
  reg [15:0] bank_tag [0:1];
  reg [19:0] bank_info[0:1];
  reg [10:0] bank_len[0:1], bank_wire_len[0:1];
  reg [1:0] bank_secure;
  reg [1:0] bank_security_start;
  reg [2:0] bank_flags[0:1];
  reg [6:0] bank_seed[0:1];
  reg [1:0] bank_nesn, bank_sn;
  reg [31:0] bank_generation[0:1];
  reg [12:0] mirror_cursor;
  reg mirror_all;
  reg [1:0] sealed_banks;
  reg [1:0] physical_valid;
  reg [2:0] physical_slot[0:1];
  reg [15:0] physical_tag[0:1];
  reg [31:0] physical_generation[0:1];
  reg [6:0] physical_seed[0:1];
  wire physical_hit = physical_valid[load_bank] && (!RESIDENT ||
       (physical_slot[load_bank]==active_slot && physical_tag[load_bank]==bank_tag[load_bank] &&
        physical_generation[load_bank]==bank_generation[load_bank] &&
        (event_whitening || physical_seed[load_bank]==tx_seed)));
  wire [195:0] frame_record, restored_frames;
  reg [7:0] frame_initialized;
  for (genvar b = 0; b < 2; b = b + 1) begin : pack_frame
    assign frame_record[98*b+:98] = {
      bank_security_start[b],
      frame_valid[b],
      sealed_banks[b],
      bank_tag[b],
      bank_len[b],
      bank_info[b],
      bank_flags[b],
      bank_secure[b],
      bank_seed[b],
      bank_sn[b],
      bank_nesn[b],
      bank_generation[b],
      active_slot
    };
  end
  if (RESIDENT) begin : frame_directory
    (* ram_style="block" *) reg [195:0] rows[0:CONTEXT_COUNT-1];
    reg [195:0] incoming;
    wire clear_row = mirror_wiping && mirror_cursor[9:0] == 0;
    wire [2:0] write_slot = clear_row ? mirror_cursor[12:10] : active_slot;
    always @(posedge s_axi_aclk) begin
      if (clear_row || save_frames) rows[write_slot] <= clear_row ? 196'd0 : frame_record;
      if (save_frames && !clear_row) incoming <= rows[target];
      if (!s_axi_aresetn || !bound || stop_config_clear) frame_initialized <= 0;
      else if (security_revoke) frame_initialized[erase_target] <= 0;
      else if (save_frames) frame_initialized[active_slot] <= 1;
    end
    assign restored_frames = frame_initialized[target] ? incoming : 196'd0;
  end else assign restored_frames = 0;
  assign tags = {bank_tag[1], bank_tag[0]};
  assign generation_mismatch = bank_generation[flags[0]] != generation;
  assign long_resident = LONG_TX && ((frame_valid[0] && bank_wire_len[0] > 255) ||
                                    (frame_valid[1] && bank_wire_len[1] > 255));
  assign reload_needed = !physical_hit || !sealed_banks[load_bank] ||
                         (!event_whitening && bank_seed[load_bank] != tx_seed);
  assign load_generation = bank_generation[load_bank];
  assign load_seed = event_whitening ? tx_seed : bank_seed[load_bank];
  assign prepared_nesn = bank_nesn[load_bank];
  assign crc32 = bank_flags[load_bank][1];
  assign connected = bank_flags[load_bank][0];
  assign empty_frame = bank_flags[load_bank][2];
  assign plain_length = bank_len[load_bank];
  assign secure_offer = SECURITY_ENABLED && bank_secure[load_bank];
  assign length = bank_wire_len[load_bank];
  wire [19:0] raw_info = bank_info[load_bank];
  assign tx_info = tx_lmac_mode ?
      {raw_info[19:5], bank_nesn[load_bank], bank_sn[load_bank], raw_info[2:0]} : raw_info;
  // The last transmitted plaintext start may still await its peer ACK when
  // the RX key is installed. Its already sealed wire representation is retained.
  assign held_security_start =
      (frame_valid == 2'b01 && tx_held[0] && bank_security_start[0]) ||
      (frame_valid == 2'b10 && tx_held[1] && bank_security_start[1]);

  reg [31:0] cipher_word;
  wire [7:0] cipher_byte = cipher_word[byte_index[1:0]*8+:8];
  // White seed belongs to EVENT rather than FRAME. Retain the two immutable
  // payloads so preparation can be repeated with a new channel seed.
  (* ram_style="block" *) reg [31:0] payload[0:(RESIDENT ? 1024*CONTEXT_COUNT : 1024)-1];
  reg [31:0] payload_q;

  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn || (RESIDENT && session_destroy)) begin
      mirror_wiping <= RESIDENT;
      mirror_all <= 1;
      mirror_cursor <= 0;
    end else if (security_revoke) begin
      mirror_cursor <= {erase_target, 10'd0};
      mirror_wiping <= 1;
      mirror_all <= 0;
    end else if (mirror_wiping) begin
      mirror_cursor <= mirror_cursor + 1'b1;
      if (mirror_all ? &mirror_cursor : &mirror_cursor[9:0]) mirror_wiping <= 0;
    end
  end
  wire [12:0] payload_addr = {RESIDENT ? active_slot : 3'd0, load_bank, byte_index[10:2]};
  wire payload_store = send_byte && !loading_event &&
      (secure_offer ? (&byte_index[1:0] || byte_index + 1'b1 == length) : byte_index[1:0] == 0);
  wire [12:0] payload_write_addr = mirror_wiping ? mirror_cursor : payload_addr;
  always @(posedge s_axi_aclk) begin
    if (mirror_wiping || payload_store)
      payload[payload_write_addr] <= mirror_wiping ? 32'd0 : secure_offer ? cipher_word : staging_q;
    payload_q <= mirror_wiping ? 0 : payload[payload_addr];
  end
  wire [31:0] payload_data = loading_event ? payload_q : staging_q;
  assign payload_byte = secure_offer && !loading_event ? cipher_byte : payload_data[byte_index[1:0]*8+:8];

  task invalidate_slot(input [2:0] slot);
    integer i;
    begin
      for (i = 0; i < 2; i = i + 1) if (physical_slot[i] == slot) physical_valid[i] <= 0;
      if (active_slot_onehot[slot]) begin
        frame_valid <= 0;
        sealed_banks <= 0;
        cipher_word <= 0;
        bank_generation[0] <= 0;
        bank_generation[1] <= 0;
      end
    end
  endtask

  // Preserve write priority: global invalidation, SEC revoke, switch restore,
  // then the accepted command. A PHY change invalidates only the waveform.
  integer bank;
  always @(posedge s_axi_aclk) begin
    if (!s_axi_aresetn) begin
      physical_valid <= 0;
      bank_secure <= 0;
      bank_wire_len[0] <= 0;
      bank_wire_len[1] <= 0;
      frame_valid <= 0;
      bank_security_start <= 0;
      sealed_banks <= 0;
    end else begin
      if (cancel_tx || !bound) begin
        sealed_banks   <= 0;
        physical_valid <= 0;
      end
      if (invalidate_phy) physical_valid <= 0;
      if (clear_config) frame_valid <= 0;
      if (sec_slot_issue) invalidate_slot(sec_slot_clear_target);
      if (restore_frames) begin
        for (bank = 0; bank < 2; bank = bank + 1) begin
          {frame_valid[bank],sealed_banks[bank],bank_tag[bank],bank_len[bank],bank_info[bank],
             bank_flags[bank],bank_secure[bank],bank_seed[bank],bank_sn[bank],bank_nesn[bank],
             bank_generation[bank]} <= restored_frames[bank*98+3+:94];
          bank_security_start[bank] <= restored_frames[bank*98+97];
          bank_wire_len[bank] <= restored_frames[bank*98+68+:11] +
              (restored_frames[bank*98+44] ? 11'd4 : 11'd0);
        end
      end

      if (write_frame) begin
        bank_generation[flags[0]] <= extended ? generation : 1;
        physical_valid[flags[0]] <= 0;
        bank_tag[flags[0]] <= staged_tag;
        bank_len[flags[0]] <= staged_length;
        bank_secure[flags[0]] <= staged_secure;
        bank_security_start[flags[0]] <= 0;
        bank_wire_len[flags[0]] <= staged_secure ? mic_length : staged_length;
        bank_info[flags[0]] <= staged_secure ? {mic_length, staged_info[8:0]} : staged_info;
        bank_flags[flags[0]] <= flags[3:1];
        bank_seed[flags[0]] <= 7'd1;
      end
      if (revoke_context) invalidate_slot(context_slot);
      if (release_frame) frame_valid[release_bank] <= 0;
      if (update_seed) bank_seed[load_bank] <= tx_seed;
      if (capture_offer) begin
        bank_sn[load_bank]   <= offer_sn;
        bank_nesn[load_bank] <= offer_nesn;
      end
      if (capture_cipher) begin
        if (byte_index[1:0] == 0) cipher_word <= {24'd0, sec_read_data};
        else cipher_word[byte_index[1:0]*8+:8] <= sec_read_data;
      end
      if (start_load) physical_valid[load_bank] <= 0;
      if (send_byte && !loading_event && !secure_offer && byte_index == 0 && connected &&
          plain_length == 3 && raw_info[1:0] == 3)
        bank_security_start[load_bank] <= payload_data[23:0] == 24'h000006;
      if (bank_prepared) begin
        physical_valid[load_bank] <= 1;
        physical_slot[load_bank] <= active_slot;
        physical_tag[load_bank] <= bank_tag[load_bank];
        physical_generation[load_bank] <= bank_generation[load_bank];
        physical_seed[load_bank] <= bank_seed[load_bank];
        sealed_banks[load_bank] <= 1;
        if (!loading_event && !tx_lmac_mode) frame_valid[load_bank] <= 1;
      end
      if (owner_prepared) frame_valid[load_bank] <= 1;
      if (clear_candidates) begin
        frame_valid <= 0;
        cipher_word <= 0;
      end
      if (clear_session) frame_valid <= 0;
    end
  end
endmodule
