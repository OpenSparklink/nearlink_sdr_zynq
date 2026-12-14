// SPDX-License-Identifier: AGPL-3.0-only
// Type-1 A1/A2 payload -> hardware framing -> long GFSK IQ.
// PREPARE seals waveform bits; FIRE begins digital generation, not RF timing.
module sle_phy_tx_frame_chain #(
    parameter integer RETAIN_PREPARED = 0,
    parameter integer DUAL_BANK = 0,
    parameter integer RUNTIME_RETENTION = 0,
    parameter integer MULTIRATE = 0
) (
    input wire clk,
    input wire rst,
    input wire cancel,
    // DUAL_BANK: stop generation without retiring sealed candidates. Used by
    // DAC transport flush; connection teardown still uses cancel.
    input wire abort_run,
    // Shared access/connection engine: access sends retire their bit bank;
    // connection candidates remain sealed for retransmission.
    input wire retain_prepared,
    input wire load_begin,
    input wire load_bank,
    output wire load_ready,
    input wire load_connect,
    input wire [10:0] load_length,
    input wire [23:0] load_lid,
    input wire [6:0] load_white_seed,
    input wire load_crc32,
    input wire [31:0] load_crc_init,
    input wire [19:0] load_info,
    input wire s_valid,
    output wire s_ready,
    input wire [7:0] s_byte,
    output wire loaded,
    input wire prepare,
    output wire prepare_ready,
    input wire fire,
    input wire fire_bank,
    input wire [1:0] fire_rate,
    input wire fire_flip,
    output wire fire_ready,
    output wire prepared,
    output wire [1:0] prepared_banks,
    output wire busy,
    output reg done,
    output wire m_valid,
    input wire m_ready,
    output wire signed [15:0] m_i,
    output wire signed [15:0] m_q,
    output wire m_last,
    output wire [(MULTIRATE ? 17 : 16):0] m_index,
    output wire [14:0] frame_bit_count,
    output reg config_reject,
    output reg [31:0] reject_count
);
  localparam [2:0] IDLE = 0, CONFIGURE = 1, START_BITS = 2, COPY_BITS = 3, READY = 4, RUN = 5;
  reg [2:0] state;
  wire control = rst || cancel;
  wire run_abort = DUAL_BANK && abort_run;
  wire keep_prepared = RUNTIME_RETENTION ? retain_prepared : RETAIN_PREPARED;
  wire f_byte_ready, f_start_ready, f_loaded;
  wire bit_valid, bit_ready, bit_value;
  wire wave_loaded;
  wire f_config_reject_event;
  reg load_bank_r, run_bank_r;
  reg [1:0] bank_prepared, bank_connect;
  reg [14:0] bank_bits[0:1];
  wire selected_bank = DUAL_BANK ? fire_bank : 1'b0;
  wire [14:0] encoded_bits;
  assign frame_bit_count = DUAL_BANK && (state == READY || state == RUN) ?
        bank_bits[state == RUN ? run_bank_r : selected_bank] : encoded_bits;
  assign prepared_banks = control ? 2'b00 : bank_prepared;

  // cfg_ready means transport admission, not content validation. Explicit A1
  // context agrees with the generic RX contract; A2 sync is checked by RTL.
  // Empty A2 (header only, D-A2-CRC) mirrors frame_tx_bits cfg_empty.
  wire load_empty = load_connect && load_info[2] && load_length == 0 && load_info[19:9] == 0;
  wire config_bad = load_empty ? 1'b0 :
        load_connect ? (load_info[2] || load_length == 0 || load_info[19:9] != load_length) :
        (load_length > 255 || load_info[19:12] != load_length || load_crc32 ||
         load_lid != 24'hffffff || load_crc_init != 32'h00555555);
  // The framer is idle in these wrapper states. Do not feed its cfg_ready
  // back through invalid_replace/cancel, which would form a combinational loop.
  assign load_ready = !control && (state == IDLE || state == READY);
  wire replace_descriptor = load_begin && load_ready;
  wire invalid_replace = replace_descriptor && config_bad;
  wire async_config_reject = f_config_reject_event;
  assign s_ready = !control && state == IDLE && !load_begin && f_byte_ready;
  assign loaded = !control && !load_begin && state == IDLE && f_loaded;
  assign prepare_ready = loaded;
  assign prepared = state == READY && bank_prepared[selected_bank] && !control && !load_begin;
  // Receive-sequence flip is defined only for the A2 header layout.
  assign fire_ready = prepared && !prepare && !run_abort && (!MULTIRATE || fire_rate != 3) &&
        !(fire_flip && !bank_connect[selected_bank]);
  assign busy = state != IDLE && state != READY;
  wire rejected = (load_begin && (!load_ready || config_bad)) || (prepare && !prepare_ready) ||
        (fire && !fire_ready) || async_config_reject;

  sle_phy_frame_tx_bits framer (
      .clk(clk),
      .rst(rst),
      .cancel(cancel || invalid_replace),
      .cfg_load(replace_descriptor && !config_bad),
      .cfg_ready(),
      .cfg_connect(load_connect),
      .cfg_length(load_length),
      .cfg_seed(load_white_seed),
      .cfg_lid(load_lid),
      .cfg_crc32(load_crc32),
      .cfg_crc_init(load_crc_init),
      .cfg_info(load_info),
      .s_valid(s_valid && state == IDLE && !load_begin),
      .s_ready(f_byte_ready),
      .s_byte(s_byte),
      .start(state == START_BITS && !control),
      .start_ready(f_start_ready),
      .loaded(f_loaded),
      .busy(),
      .done(),
      .m_valid(bit_valid),
      .m_ready(bit_ready),
      .m_bit(bit_value),
      .m_last(),
      .m_index(),
      .frame_bit_count(encoded_bits),
      .reject_count(),
      .write_reject_count(),
      .cfg_reject_event(f_config_reject_event)
  );
  // count15/index17 are derived by the wave primitive from MAX_BITS. Maximum
  // A2: 96+8*2047=16472 bits; IQ count=8+4*(16472+10)+8=65944.
  // A2 receive-sequence (NESN) flip: frame bit 36 = sync32 + info bit 4;
  // CRC12 bits 52..63 XOR 0xa25 = CRC12 of that single-bit difference with
  // zero init (CRC linearity; whitening is data-independent). Header CRC
  // is outside the body CRC (frame_tx_bits PAYLOAD/BODY_CRC). .
  sle_phy_gfsk_tx #(
      .MAX_BITS (16472),
      .MULTIRATE(MULTIRATE),
      .FLIP_BIT (36),
      .CRC_BASE (52),
      .CRC_MASK (12'ha25),
      .DUAL_BANK(DUAL_BANK)
  ) wave (
      .clk(clk),
      .rst(rst),
      .cancel(cancel || (!DUAL_BANK && replace_descriptor)),
      .abort_run(run_abort),
      .cfg_load(state == CONFIGURE && !control),
      .cfg_bank(load_bank_r),
      .cfg_bit_count(encoded_bits),
      .start(fire && fire_ready),
      .start_bank(selected_bank),
      .start_rate(fire_rate),
      .start_flip(fire_flip),
      .s_valid(bit_valid),
      .s_ready(bit_ready),
      .s_bit(bit_value),
      .loaded(wave_loaded),
      .busy(),
      .m_valid(m_valid),
      .m_ready(m_ready),
      .m_i(m_i),
      .m_q(m_q),
      .m_last(m_last),
      .m_index(m_index),
      .reject_count(),
      .write_reject_count()
  );
  always @(posedge clk) begin
    if (rst) begin
      reject_count  <= 0;
      config_reject <= 0;
    end else begin
      config_reject <= !cancel && (invalid_replace || async_config_reject);
      if (!cancel && rejected && reject_count != 32'hffffffff) reject_count <= reject_count + 1'b1;
    end
    if (control) begin
      state <= IDLE;
      done <= 0;
      load_bank_r <= 0;
      run_bank_r <= 0;
      bank_prepared <= 0;
      bank_connect <= 0;
      bank_bits[0] <= 0;
      bank_bits[1] <= 0;
    end else if (run_abort && state == RUN) begin
      state <= READY;
      done  <= 0;
      if (!keep_prepared) bank_prepared[run_bank_r] <= 0;
    end else begin
      done <= 0;
      // Every admitted replacement retires the selected bank's waveform,
      // including malformed input and later asynchronous LID rejection.
      // Busy requests are rejected without disrupting promised IQ.
      if (replace_descriptor) begin
        state <= IDLE;
        load_bank_r <= DUAL_BANK ? load_bank : 1'b0;
        bank_prepared[DUAL_BANK ? load_bank : 1'b0] <= 0;
        bank_connect[DUAL_BANK ? load_bank : 1'b0] <= load_connect;
      end else
        case (state)
          IDLE: if (prepare && prepare_ready) state <= CONFIGURE;
          CONFIGURE: state <= START_BITS;
          START_BITS: if (f_start_ready) state <= COPY_BITS;
          COPY_BITS:
          if (wave_loaded) begin
            state <= READY;
            bank_prepared[load_bank_r] <= 1;
            bank_bits[load_bank_r] <= encoded_bits;
          end
          READY:
          if (fire && fire_ready) begin
            state <= RUN;
            run_bank_r <= selected_bank;
          end
          RUN:
          if (m_valid && m_ready && m_last) begin
            state <= keep_prepared || DUAL_BANK ? READY : IDLE;
            if (!keep_prepared) bank_prepared[run_bank_r] <= 0;
            done <= 1;
          end
          default: state <= IDLE;
        endcase
    end
  end
endmodule
