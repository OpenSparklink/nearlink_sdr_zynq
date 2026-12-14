// SPDX-License-Identifier: AGPL-3.0-only
// TIMED_REPLY feasibility leaf, single clock and single operation. Not a production SEC ABI.
// AES-128 CCM: nonce=13 bytes, AAD={8'h00}, tag=4 bytes, L=2.
// Byte zero occupies the MSBs of key/nonce/tag. Payload is in wire byte order.
// CAPACITY is 1..2043; default profile is 251. ID is opaque, owned by caller.
//
// load_begin and start are one-cycle requests, rejected when not ready; rejected
// requests do not disturb the accepted operation. Simultaneous begin/start is
// rejected. Bytes use conventional ready/valid; !ready never accepts a byte.
// Default: start only after all bytes loaded. STREAM_INPUT permits overlap;
// finish qualifies the complete frame and captures the late expected MIC.
// Caller keeps valid/data stable across stalls; load/start fields latch once.
// Stream finish is accepted once after all payload bytes have been accepted;
// expected_tag and finish_ok are sampled on that edge. A missing byte or finish
// has no time bound and requires caller cancellation or reset.
//
// result_valid/status/id/length/tag remain sealed until consume or cancel/reset.
// status: 0=success, 1=MIC failure, 2=cancelled, 3=frame disqualified.
// Only success exposes bytes; finish_ok=0 takes precedence over MIC failure.
// out_valid/out_ready drains bytes once; consume may explicitly discard unread
// bytes. Completion metadata persists even after the final byte handshake.
// cancel dominates every handshake and converts an occupied operation to a
// cancelled sealed result after clearing. Repeated cancel cannot restart an
// already destructive clear. Reset abandons the operation, then clears memory.
//
// Clear scans BOTH CAPACITY-byte memories (one address/clock); successful finish
// clears input/scratch/key/core but retains the authorized result buffer.
// clear_done means a full destructive clear completed, NOT successful output
// consumption. No reuse until clear completes. Reset must be clocked; after
// release exactly CAPACITY clocks clear memory. A stopped clock gives no bound.
// All processing is independent of consumers; load, sealed wait and output
// stalls have no unconditional time bound. No nonce/session management or KDF.
// In default non-streaming mode with the pinned core and a running clock,
// start -> result_valid is exactly
// CAPACITY + 179 + 2*P + 109*ceil(P/16) clocks for encrypt/decrypt/bad MIC.
// This includes 16 key-setup clocks, 54 per AES call (2*ceil(P/16)+3),
// 2 per payload byte, 1 MAC-build per payload block, 1 tag-check, and scrub.
// cancel/consume edge -> destructive clear completion is CAPACITY clocks.
// SECURE AES8=1 reuses the pinned 8-bit forward core. Its exact buffered contract
// is CAPACITY+540+2*P+359*ceil(P/16); CAPACITY>=200 covers its zero-block scrub.
// AES8=0 preserves the existing secworks contract above.
module sle_sec_ccm #(
    parameter integer CAPACITY = 251,
    parameter integer ID_WIDTH = 64,
    parameter integer STREAM_INPUT = 0,
    parameter integer AES8 = 0,
    parameter integer FAST_AES = 0,
    // Single AES8 on fast_clk, issuing a MAC and a counter per mailbox round trip.
    parameter PAIRED_BLOCKS = 0,
    // Separate the local business reset from the common AES mailbox reset.
    parameter SEPARATE_AES_RESET = 0,
    parameter SHARED_AES = 0
) (
    // Fast clock request {scrub, next, key, block}; reply {cleared, grant, valid, result}.
    output wire [257:0] ccm_aes_request,
    input wire [130:0] ccm_aes_reply,
    // Ignored in legacy mode, so existing unconnected callers remain valid.
    input wire aes_reset,
    input wire fast_clk,
    input wire clk,
    rst,
    cancel,
    input wire load_begin,
    output wire load_ready,
    input wire decrypt,
    input wire [10:0] length,
    input wire [ID_WIDTH-1:0] operation_id,
    input wire [127:0] key,
    input wire [103:0] nonce,
    input wire [31:0] expected_tag,
    input wire finish_valid,
    output wire finish_ready,
    input wire finish_ok,
    input wire in_valid,
    output wire in_ready,
    input wire [7:0] in_data,
    input wire start,
    output wire start_ready,
    output reg reject,
    output reg [1:0] reject_reason,  // 1=occupied, 2=length, 3=incomplete/conflict
    output reg [ID_WIDTH-1:0] reject_id,
    output wire result_valid,
    output reg [1:0] result_status,
    output reg [ID_WIDTH-1:0] result_id,
    output reg [10:0] result_length,
    output wire [31:0] result_tag,
    input wire consume,
    output wire out_valid,
    input wire out_ready,
    output wire [7:0] out_data,
    output wire out_last,
    output reg clear_done,
    output wire quiescent,  // state-only reuse fence, independent of offered commands
    // Unqualified sealed-state taps for a multiplexing wrapper. The wrapper must
    // apply rst/cancel/consume of the selected client exactly as the gated
    // result/out ports above; these taps alone are never a permission.
    output wire sealed_tap,
    output wire out_held_tap,
    output wire out_last_tap,
    output wire [7:0] out_byte_tap,
    output wire [31:0] tag_tap
);
  generate
    if (CAPACITY < (AES8 ? 200 : 1) || CAPACITY > 2043 || ID_WIDTH < 1) begin : invalid_parameters
      initial $error("invalid CCM capacity/identity width; AES8 requires CAPACITY>=200");
    end
  endgenerate
  localparam [3:0] CLEAR = 0, IDLE = 1, LOAD = 2, KEY_KICK = 3, KEY_WAIT = 4, AES_KICK = 5,
        AES_WAIT = 6, READ_BYTE = 7, USE_BYTE = 8, MAC_BUILD = 9, CHECK_TAG = 10, SEALED = 11, PAIR_BUILD = 12;
  localparam [2:0] B0 = 0, AAD = 1, TAG_MASK = 2, CTR = 3, MAC = 4;
  reg [3:0] state;
  reg [2:0] aes_kind;
  // The long TX profile shares this RAM with latency-sensitive RX.
  // Scrub eight adjacent bytes per fast edge, including the final padding.
  // Source accesses stay byte-wide and fenced throughout CLEAR.
  localparam SCRUB_BYTES = FAST_AES && CAPACITY > 251 ? 8 : 1;
  localparam SCRUB_WORDS = (CAPACITY + SCRUB_BYTES - 1) / SCRUB_BYTES;
  localparam RAM_BYTES   = SCRUB_BYTES * SCRUB_WORDS;
  (* ram_style="block" *)reg [7:0] input_mem [0:RAM_BYTES-1];
  (* ram_style="block" *)reg [7:0] output_mem[0:RAM_BYTES-1];
  wire [7:0] input_q, output_q;
  reg output_valid;
  reg [10:0] loaded, pos, clear_pos, read_pos;
  reg [ 3:0] lane;
  reg [15:0] counter;
  reg decrypt_reg, keep_output, publish_result, core_live;
  reg finished, finish_qualified, clear_token;
  reg [127:0] key_reg, aes_block, chain, plain_block, stream;
  reg [103:0] nonce_reg;
  reg [31:0] tag_in, tag_mask, tag_calc;
  wire core_ready, core_valid, aes_cleared;
  wire fast_scrub_write, fast_scrub_output;
  wire [10:0] fast_scrub_address;
  wire [127:0] core_result, counter_result;
  wire enabled = !rst && !cancel;
  // While AES computes MAC(i-1) and CTR(i), gather the next input block
  // and drain the preceding transformed block into the private output RAM.
  reg [127:0] packed_input, emit_block;
  reg [10:0] pack_address, emit_address;
  reg [4:0] pack_count, emit_count;
  reg [3:0] emit_lane;
  wire pair_active = PAIRED_BLOCKS && state != CLEAR && state != IDLE && state != SEALED;
  wire pack_read = pair_active && pack_address < loaded && pack_count != 16;
  reg pack_read_q;
  reg [3:0] pack_lane_q;
  wire pack_complete = !pack_read_q && pack_count != 0 &&
      (pack_count == 16 || pack_address == result_length);
  wire block_answer_ready = state == AES_WAIT && core_ready && core_valid &&
      (aes_kind == AAD || (aes_kind == MAC && pos != result_length));
  wire pair_build = PAIRED_BLOCKS && enabled && (state == PAIR_BUILD || block_answer_ready) &&
      pack_complete && emit_count == 0;
  wire [127:0] transformed = packed_input ^ counter_result;
  wire [127:0] mac_plain;
  genvar byte_no;
  for (byte_no = 0; byte_no < 16; byte_no = byte_no + 1) begin : mac_padding
    assign mac_plain[127-byte_no*8-:8] = byte_no < pack_count ?
        (decrypt_reg ? transformed[127-byte_no*8-:8] : packed_input[127-byte_no*8-:8]) : 8'd0;
  end
  wire accepted_cancel = cancel && state != IDLE && (state != CLEAR || keep_output);
  wire [7:0] stream_byte = stream[127-8*lane-:8];
  wire [7:0] plain_byte = decrypt_reg ? input_q ^ stream_byte : input_q;

  // Source-port prefetch overlaps the current byte with the next RAM read.
  wire read_next = !PAIRED_BLOCKS && FAST_AES && state == USE_BYTE && lane != 15 &&
        pos + 11'd1 < result_length && (!STREAM_INPUT || pos + 11'd1 < loaded);
  wire read_first = !PAIRED_BLOCKS && FAST_AES && state == AES_WAIT && aes_kind == CTR &&
        core_ready && core_valid && (!STREAM_INPUT || pos < loaded);
  wire input_fetch = (state == READ_BYTE && (!STREAM_INPUT || pos < loaded)) ||
        read_next || read_first || pack_read;
  wire [10:0] input_fetch_address = PAIRED_BLOCKS ? pack_address : read_next ? pos + 11'd1 : pos;

  assign quiescent  = !rst && state == IDLE;
  assign load_ready = enabled && state == IDLE && !start;
  wire computing = (state >= KEY_KICK && state <= CHECK_TAG) || state == PAIR_BUILD;
  assign in_ready = enabled && loaded < result_length &&
        (state == LOAD || (STREAM_INPUT && computing)) &&
        (!FAST_AES || !input_fetch);
  assign finish_ready = enabled && STREAM_INPUT && !finished && loaded == result_length &&
        (state == LOAD || computing);
  assign start_ready = enabled && state == LOAD && (STREAM_INPUT || loaded == result_length) &&
        !load_begin;
  assign result_valid = enabled && state == SEALED;
  assign result_tag = result_valid && result_status == 0 ? tag_calc : 32'b0;
  assign out_valid = result_valid && result_status == 0 && output_valid && !consume;
  assign out_data = out_valid ? output_q : 8'b0;
  assign out_last = out_valid && read_pos == result_length;
  assign sealed_tap = state == SEALED;
  assign out_held_tap = result_status == 0 && output_valid;
  assign out_last_tap = read_pos == result_length;
  assign out_byte_tap = output_q;
  assign tag_tap = tag_calc;

  // The pinned core is unchanged. Constant forward/128 configuration prunes
  // the inverse datapath in synthesis. Its reset clears expanded keys too.
  // rst is clocked by this adapter's contract. core_live is cleared on that
  // same edge, on cancellation and before scrub, so use the register directly.
  // A combinational rst/core_live gate can glitch the upstream asynchronous
  // reset tree; it is not needed for the adapter's synchronous reset behavior.
  if (!(AES8 && FAST_AES)) assign ccm_aes_request = 0;
  generate
    if (AES8 && FAST_AES) begin : fast_serial_core
      localparam BLOCK_BITS   = PAIRED_BLOCKS ? 256 : 128;
      localparam REQUEST_BITS = PAIRED_BLOCKS ? 130 : 128;
      // Payload prefetch overlaps B0/AAD. Build these headers from the held
      // nonce/length so packed_input can collect payload on those same clocks.
      wire [127:0] pair_header = aes_kind == B0 ? {8'h49, nonce_reg, 5'b0, result_length} :
          128'h00010000000000000000000000000000;
      wire [REQUEST_BITS-1:0] block_request = {
        !pair_build && aes_kind == B0,
        !pair_build || pack_address != result_length,
        PAIRED_BLOCKS ? (pair_build ? mac_plain : pair_header) : aes_block
      };
      wire [BLOCK_BITS-1:0] block_answer;
      assign core_result = PAIRED_BLOCKS ? {block_answer[127:96], 96'b0} : block_answer[127:0];
      assign counter_result = block_answer[BLOCK_BITS-1-:128];
      sle_sec_aes8_cdc #(
          .CAPACITY(SCRUB_WORDS),
          .LOCAL_RESET_RELEASE(SEPARATE_AES_RESET),
          .PAIRED_BLOCKS(PAIRED_BLOCKS),
          .SHARED_AES(SHARED_AES)
      ) core (
          .ccm_aes_request(ccm_aes_request),
          .ccm_aes_reply(ccm_aes_reply),
          .clear_token(clear_token),
          .keep_output(keep_output),
          .scrub_write(fast_scrub_write),
          .scrub_output(fast_scrub_output),
          .scrub_address(fast_scrub_address),
          .clk(clk),
          .rst(SEPARATE_AES_RESET ? aes_reset : rst),
          .fast_clk(fast_clk),
          .reset_n(core_live),
          .next(state == AES_KICK || pair_build),
          .key(key_reg),
          .block(block_request),
          .ready(core_ready),
          .result(block_answer),
          .result_valid(core_valid),
          .cleared(aes_cleared)
      );
    end else if (AES8) begin : serial_core
      assign aes_cleared = 1'b1;
      assign {fast_scrub_write, fast_scrub_output, fast_scrub_address} = 0;
      sle_sec_aes8 core (
          .clk(clk),
          .reset_n(core_live),
          .next(state == AES_KICK),
          .key(key_reg),
          .block(aes_block),
          .ready(core_ready),
          .result(core_result),
          .result_valid(core_valid)
      );
    end else begin : standard_core
      assign aes_cleared = 1'b1;
      assign {fast_scrub_write, fast_scrub_output, fast_scrub_address} = 0;
      aes_core core (
          .clk(clk),
          .reset_n(core_live),
          .init(state == KEY_KICK),
          .next(state == AES_KICK),
          .encdec(1'b1),
          .keylen(1'b0),
          .key({key_reg, 128'b0}),
          .block(aes_block),
          .ready(core_ready),
          .result(core_result),
          .result_valid(core_valid)
      );
    end
  endgenerate

  // Select each single write port before its memory process. A held cancel
  // must not stop an already destructive CLEAR; keep_output still protects
  // only the authenticated result until consume or an accepted cancel.
  wire scrub_write = !FAST_AES && !rst && state == CLEAR && !accepted_cancel;
  wire input_write = scrub_write || (in_valid && in_ready);
  wire [10:0] input_write_addr = scrub_write ? clear_pos : loaded;
  wire [7:0] input_write_data = scrub_write ? 8'd0 : in_data;
  wire emit_write = pair_active && enabled && emit_count != 0;
  wire output_write = (scrub_write && !keep_output) || (enabled && state == USE_BYTE) || emit_write;
  wire [10:0] output_write_addr = scrub_write ? clear_pos : PAIRED_BLOCKS ? emit_address : pos;
  wire [7:0]
        output_write_data = scrub_write ? 8'd0 : PAIRED_BLOCKS ? emit_block[127-8*emit_lane-:8] : decrypt_reg ? plain_byte : input_q ^ stream_byte;
  // FAST_AES uses one source read/write port plus one fast scrub port.
  // Input acceptance pauses only for an actual source read. An unfilled
  // byte can therefore arrive while READ_BYTE waits; no read/write collision.
  // The fast port writes only while CCM is fenced in CLEAR.
  wire [10:0] input_port_address = input_write ? input_write_addr : input_fetch_address;
  wire [10:0] output_port_address = output_write ? output_write_addr : read_pos;
  wire read_clear = rst || accepted_cancel || state == CLEAR;
  wire output_read = state == SEALED && !consume && result_status == 0 &&
        (!output_valid || out_ready);
  wire output_clear = read_clear || (state == SEALED && consume) ||
                      (output_read && read_pos >= result_length);
  // Scrub has its own write port. Source reads stay synchronous and
  // private read registers clear with the operation, including unused lanes.
  if (SCRUB_BYTES == 1) begin : byte_memory
    reg [7:0] in_q, out_q;
    always @(posedge clk) if (input_write) input_mem[input_port_address] <= input_write_data;
    always @(posedge clk) if (output_write) output_mem[output_port_address] <= output_write_data;
    if (FAST_AES) begin : fast_memory_scrub
      always @(posedge fast_clk) begin
        if (fast_scrub_write) input_mem[fast_scrub_address] <= 0;
        if (fast_scrub_output) output_mem[fast_scrub_address] <= 0;
      end
    end
    always @(posedge clk) begin
      if (read_clear) in_q <= 0;
      else if (input_fetch) in_q <= input_mem[FAST_AES ? input_port_address : pos];
    end
    always @(posedge clk) begin
      if (output_clear) out_q <= 0;
      else if (output_read) out_q <= output_mem[FAST_AES ? output_port_address : read_pos];
    end
    assign input_q  = in_q;
    assign output_q = out_q;
  end else begin : striped_memory
    reg [2:0] in_lane, out_lane;
    wire [63:0] input_word, output_word;
    always @(posedge clk) begin
      if (input_fetch) in_lane <= input_port_address[2:0];
      if (output_read) out_lane <= output_port_address[2:0];
    end
    // Each 32-bit true dual-port RAM has one synchronous byte-enabled
    // source port and one full-word fast scrub port. CLEAR fences the two.
    for (genvar half = 0; half < 2; half = half + 1) begin : word_ram
      wire [3:0] input_enable = input_write && input_port_address[2] == half ?
          4'b0001 << input_port_address[1:0] : 0;
      wire [3:0] output_enable = output_write && output_port_address[2] == half ?
          4'b0001 << output_port_address[1:0] : 0;
      sle_sec_ccm_word_ram #(
          .DEPTH(SCRUB_WORDS)
      ) input_ram (
          .clk(clk),
          .clear(read_clear),
          .read(input_fetch),
          .address(input_port_address[10:3]),
          .write_enable(input_enable),
          .data({4{input_write_data}}),
          .result(input_word[half*32+:32]),
          .fast_clk(fast_clk),
          .scrub_enable({4{fast_scrub_write}}),
          .scrub_address(fast_scrub_address[7:0])
      );
      sle_sec_ccm_word_ram #(
          .DEPTH(SCRUB_WORDS)
      ) output_ram (
          .clk(clk),
          .clear(output_clear),
          .read(output_read),
          .address(output_port_address[10:3]),
          .write_enable(output_enable),
          .data({4{output_write_data}}),
          .result(output_word[half*32+:32]),
          .fast_clk(fast_clk),
          .scrub_enable({4{fast_scrub_output}}),
          .scrub_address(fast_scrub_address[7:0])
      );
    end
    assign input_q  = input_word[in_lane*8+:8];
    assign output_q = output_word[out_lane*8+:8];
  end

  always @(posedge clk) begin
    if (read_clear || state == IDLE) begin
      pack_address <= 0;
      pack_count <= 0;
      pack_read_q <= 0;
      pack_lane_q <= 0;
      packed_input <= 0;
      emit_block <= 0;
      emit_address <= 0;
      emit_count <= 0;
      emit_lane <= 0;
    end else if (PAIRED_BLOCKS) begin
      pack_read_q <= pack_read;
      if (pack_read) begin
        pack_lane_q  <= pack_count[3:0];
        pack_count   <= pack_count + 1'b1;
        pack_address <= pack_address + 1'b1;
      end
      if (pack_read_q) packed_input[127-8*pack_lane_q-:8] <= input_q;
      if (pair_build) begin
        pack_count <= 0;
        emit_block <= transformed;
        emit_count <= pack_count;
        emit_lane  <= 0;
      end else if (emit_write) begin
        emit_address <= emit_address + 1'b1;
        emit_count <= emit_count - 1'b1;
        emit_lane <= emit_lane + 1'b1;
      end
    end
  end
  always @(posedge clk) begin
    reject <= 0;
    clear_done <= 0;
    if (rst) begin
      state <= CLEAR;
      clear_token <= 0;
      clear_pos <= 0;
      keep_output <= 0;
      publish_result <= 0;
      result_status <= 0;
      result_id <= 0;
      result_length <= 0;
      reject <= 0;
      reject_reason <= 0;
      reject_id <= 0;
    end else if (accepted_cancel) begin
      clear_token <= ~clear_token;
      state <= CLEAR;
      clear_pos <= 0;
      keep_output <= 0;
      publish_result <= 1;
      result_status <= 2;
    end else begin
      if (load_begin) begin
        if (start || state != IDLE || length == 0 || length > CAPACITY || length > 2043) begin
          reject <= 1;
          reject_id <= operation_id;
          reject_reason <= start ? 3 : state != IDLE ? 1 : 2;
        end
      end else if (start && !start_ready) begin
        reject <= 1;
        reject_id <= operation_id;
        reject_reason <= 3;
      end
      if (in_valid && in_ready) loaded <= loaded + 1'b1;
      if (finish_valid && finish_ready) begin
        tag_in <= expected_tag;
        finish_qualified <= finish_ok;
        finished <= 1;
      end
      case (state)
        CLEAR: begin
          if (FAST_AES || clear_pos == CAPACITY - 1) begin
            if (aes_cleared) begin
              clear_done <= !keep_output;
              state <= publish_result ? SEALED : IDLE;
            end
          end else clear_pos <= clear_pos + 1'b1;
        end
        IDLE:
        if (load_begin && load_ready && length != 0 && length <= CAPACITY && length <= 2043) begin
          result_id <= operation_id;
          result_length <= length;
          result_status <= 0;
          decrypt_reg <= decrypt;
          key_reg <= key;
          nonce_reg <= nonce;
          tag_in <= STREAM_INPUT ? 0 : expected_tag;
          finished <= 0;
          finish_qualified <= 0;
          tag_calc <= 0;
          loaded <= 0;
          read_pos <= 0;
          state <= LOAD;
        end
        LOAD: begin
          if (start && start_ready) begin
            core_live <= 1;
            state <= KEY_KICK;
          end
        end
        KEY_KICK: state <= KEY_WAIT;
        KEY_WAIT:
        if (core_ready) begin
          if (!PAIRED_BLOCKS) aes_block <= {8'h49, nonce_reg, 5'b0, result_length};
          aes_kind <= B0;
          state <= AES_KICK;
        end
        AES_KICK: state <= AES_WAIT;
        AES_WAIT:
        if (core_ready && core_valid) begin
          case (aes_kind)
            B0: begin
              if (!PAIRED_BLOCKS) aes_block <= core_result ^ 128'h00010000000000000000000000000000;
              aes_kind <= AAD;
              if (PAIRED_BLOCKS) tag_mask <= counter_result[127:96];
              state <= AES_KICK;
            end
            AAD:
            if (PAIRED_BLOCKS) state <= PAIR_BUILD;
            else begin
              chain <= core_result;
              aes_block <= {8'h01, nonce_reg, 16'b0};
              aes_kind <= TAG_MASK;
              state <= AES_KICK;
            end
            TAG_MASK:
            if (!PAIRED_BLOCKS) begin
              tag_mask <= core_result[127:96];
              counter <= 1;
              pos <= 0;
              aes_block <= {8'h01, nonce_reg, 16'd1};
              aes_kind <= CTR;
              state <= AES_KICK;
            end
            CTR:
            if (!PAIRED_BLOCKS) begin
              stream <= core_result;
              plain_block <= 0;
              lane <= 0;
              state <= read_first ? USE_BYTE : READ_BYTE;
            end
            MAC:
            if (PAIRED_BLOCKS) begin
              if (pos == result_length) begin
                tag_calc <= core_result[127:96] ^ tag_mask;
                state <= CHECK_TAG;
              end else state <= PAIR_BUILD;
            end else begin
              chain <= core_result;
              if (pos == result_length - 1'b1) begin
                tag_calc <= core_result[127:96] ^ tag_mask;
                state <= CHECK_TAG;
              end else begin
                pos <= pos + 1'b1;
                counter <= counter + 1'b1;
                aes_block <= {8'h01, nonce_reg, counter + 16'd1};
                aes_kind <= CTR;
                state <= AES_KICK;
              end
            end
            default: state <= CHECK_TAG;
          endcase
        end
        READ_BYTE:
        if (!STREAM_INPUT || pos < loaded) begin
          state <= USE_BYTE;
        end
        USE_BYTE:
        if (!PAIRED_BLOCKS) begin
          plain_block[127-8*lane-:8] <= plain_byte;
          if (lane == 15 || pos == result_length - 1'b1) state <= MAC_BUILD;
          else begin
            pos   <= pos + 1'b1;
            lane  <= lane + 1'b1;
            state <= read_next ? USE_BYTE : READ_BYTE;
          end
        end
        PAIR_BUILD: begin
          // The completed AES pair is held until the next input block is ready.
        end
        MAC_BUILD:
        if (!PAIRED_BLOCKS) begin
          aes_block <= chain ^ plain_block;
          aes_kind <= MAC;
          state <= AES_KICK;
        end
        CHECK_TAG:
        if ((!STREAM_INPUT || finished) && (!PAIRED_BLOCKS || emit_count == 0)) begin
          // Full 32-bit reduction, same schedule for every MIC value.
          keep_output <= (!STREAM_INPUT || finish_qualified) &&
                        (!decrypt_reg || !(|(tag_calc ^ tag_in)));
          result_status <= STREAM_INPUT && !finish_qualified ? 3 :
                        decrypt_reg && (|(tag_calc ^ tag_in)) ? 1 : 0;
          publish_result <= 1;
          clear_token <= ~clear_token;
          clear_pos <= 0;
          core_live <= 0;
          state <= CLEAR;
        end
        SEALED: begin
          if (consume) begin
            clear_token <= ~clear_token;
            state <= CLEAR;
            clear_pos <= 0;
            keep_output <= 0;
            publish_result <= 0;
            output_valid <= 0;
          end else if (result_status == 0 && (!output_valid || out_ready)) begin
            if (read_pos < result_length) begin
              output_valid <= 1;
              read_pos <= read_pos + 1'b1;
            end else begin
              output_valid <= 0;
            end
          end
        end
        default: begin
          clear_token <= ~clear_token;
          state <= CLEAR;
          clear_pos <= 0;
          keep_output <= 0;
          publish_result <= 0;
        end
      endcase
      if (pair_build) begin
        pos <= pack_address;
        aes_kind <= MAC;
        state <= AES_WAIT;
      end
    end
    // Clear all transient secrets and the core, including its key schedule.
    // Successful tag_calc is public result metadata and retained until consume.
    if (rst || accepted_cancel || state == CLEAR) begin
      // A local reset/cancel may arrive during the serial core's byte feed.
      // Retain its key through the outstanding ACK and the subsequent scrub.
      if (!(AES8 && FAST_AES) || (SEPARATE_AES_RESET ? aes_reset : rst) || aes_cleared)
        key_reg <= 0;
      nonce_reg <= 0;
      tag_in <= 0;
      tag_mask <= 0;
      aes_block <= 0;
      plain_block <= 0;
      stream <= 0;
      chain <= 0;
      output_valid <= 0;
      core_live <= 0;
      loaded <= 0;
      pos <= 0;
      read_pos <= 0;
      lane <= 0;
      counter <= 0;
      aes_kind <= B0;
      decrypt_reg <= 0;
      finished <= 0;
      finish_qualified <= 0;
      if (rst || accepted_cancel || !keep_output) tag_calc <= 0;
    end
  end
endmodule

// Matching byte enables on both ports preserve the 7-series TDP template.
// Only the source clock reads. The fast clock can only write zeros.
(* keep_hierarchy="yes" *)
module sle_sec_ccm_word_ram #(
    parameter integer DEPTH = 190
) (
    input wire clk,
    clear,
    read,
    input wire [7:0] address,
    input wire [3:0] write_enable,
    input wire [31:0] data,
    output reg [31:0] result,
    input wire fast_clk,
    input wire [3:0] scrub_enable,
    input wire [7:0] scrub_address
);
  (* ram_style="block" *) reg [31:0] mem[0:DEPTH-1];
  integer i, j;
  always @(posedge clk) begin
    for (i = 0; i < 4; i = i + 1) if (write_enable[i]) mem[address][i*8+:8] <= data[i*8+:8];
    if (clear) result <= 0;
    else if (read) result <= mem[address];
  end
  always @(posedge fast_clk) begin
    for (j = 0; j < 4; j = j + 1) if (scrub_enable[j]) mem[scrub_address][j*8+:8] <= 8'd0;
  end
endmodule
