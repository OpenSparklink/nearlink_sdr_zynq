// SPDX-License-Identifier: AGPL-3.0-only
// Both producers share the selected bank and one DAC stream. LOAD is the
// registered-ready handshake from the launch controller.
module sle_phy_tx_wave_select #(
    parameter integer LONG_TX = 0,
    parameter integer MULTIRATE = 0,
    parameter integer FT2_ENABLE = 0
) (
    input wire clk,
    resetn,
    input wire transport_cancel,
    producer_cancel,
    retain_prepared,
    input wire [1:0] rate,
    input wire ft2,
    ft2_factory,
    ft2_pilot4,
    input wire load,
    load_bank,
    connect,
    crc32,
    input wire [10:0] length,
    input wire [23:0] lid,
    input wire [6:0] seed,
    input wire [19:0] info,
    input wire [31:0] crc_init,
    input wire byte_valid,
    input wire [7:0] byte_data,
    input wire prepare,
    fire,
    selected_bank,
    selected_flip,
    output wire wave_load_ready,
    byte_ready,
    wave_loaded,
    output wire wave_prepare_ready,
    wave_fire_ready,
    output wire [1:0] banks,
    output wire [16:0] bank0_samples,
    bank1_samples,
    output wire load_long,
    output wire wave_busy,
    wave_reject,
    output wire wave_valid,
    input wire wave_ready,
    output wire signed [15:0] wave_i,
    wave_q,
    output wire wave_last
);
  reg [16:0] bank_samples[0:1];
  reg ft2_samples_pending, ft2_samples_bank;
  // From sync word through CRC, excluding the preamble and the two ramps.
  wire [16:0] encoded_samples_4sps = connect && length == 0 ? 17'd256 :
      {1'b0, length, 5'b0} + (connect && crc32 ? 17'd384 : 17'd352);
  wire use_ft2 = FT2_ENABLE && ft2;
  wire ft1_1m_16 = !use_ft2 && MULTIRATE && rate == 3;
  wire [16:0] legacy_samples = encoded_samples_4sps + 17'd56;
  wire [16:0] waveform_samples = ft1_1m_16 ? (legacy_samples << 2) : MULTIRATE && rate == 1 ? (encoded_samples_4sps << 1) + 17'd192 :
                                 MULTIRATE && rate == 2 ? encoded_samples_4sps + 17'd176 :
                                                         legacy_samples;
  wire [16:0] ft2_samples;
  assign bank0_samples = bank_samples[0];
  assign bank1_samples = bank_samples[1];
  assign load_long = LONG_TX && use_ft2 && connect && !ft2_factory &&
            rate == 2 && !ft2_pilot4 && length > 255;
  always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
      bank_samples[0] <= 0;
      bank_samples[1] <= 0;
      ft2_samples_pending <= 0;
      ft2_samples_bank <= 0;
    end else begin
      // The FT2 layout result is registered at LOAD, well before PREPARE
      // seals the bank. Keep the count associated with that LOAD's bank.
      ft2_samples_pending <= 0;
      if (ft2_samples_pending) bank_samples[ft2_samples_bank] <= ft2_samples;
      if (load && !transport_cancel) begin
        if (use_ft2) begin
          ft2_samples_pending <= 1;
          ft2_samples_bank <= load_bank;
        end else bank_samples[load_bank] <= waveform_samples;
      end
    end
  end

  // The physical DAC FIFO consumes every 16 MS/s request. Hold the legacy
  // modulator word on its ready/valid interface until four FIFO writes land.
  reg [1:0] repeat_index;
  wire advance_wave = !ft1_1m_16 || &repeat_index;
  always @(posedge clk) begin
    if (!resetn || transport_cancel || producer_cancel || !wave_valid) repeat_index <= 0;
    else if (wave_ready) repeat_index <= repeat_index + 1'b1;
  end

  wire ft1_wave_load_ready, ft1_byte_ready, ft1_wave_loaded, ft1_wave_prepare_ready, ft1_wave_fire_ready;
  wire [1:0] ft1_banks;
  wire ft1_wave_busy, ft1_wave_valid;
  wire signed [15:0] ft1_wave_i, ft1_wave_q;
  wire ft1_wave_last, ft1_wave_reject;
  wire ft2_wave_load_ready, ft2_byte_ready, ft2_wave_loaded, ft2_wave_prepare_ready, ft2_wave_fire_ready;
  wire [1:0] ft2_banks;
  wire ft2_wave_busy, ft2_wave_valid;
  wire signed [15:0] ft2_wave_i, ft2_wave_q;
  wire ft2_wave_last, ft2_wave_reject;
  assign wave_load_ready = use_ft2 ? ft2_wave_load_ready : ft1_wave_load_ready;
  assign byte_ready = use_ft2 ? ft2_byte_ready : ft1_byte_ready;
  assign wave_loaded = use_ft2 ? ft2_wave_loaded : ft1_wave_loaded;
  assign wave_prepare_ready = use_ft2 ? ft2_wave_prepare_ready : ft1_wave_prepare_ready;
  assign wave_fire_ready = use_ft2 ? ft2_wave_fire_ready : ft1_wave_fire_ready;
  assign banks = use_ft2 ? ft2_banks : ft1_banks;
  assign wave_busy = use_ft2 ? ft2_wave_busy : ft1_wave_busy;
  assign wave_valid = use_ft2 ? ft2_wave_valid : ft1_wave_valid;
  assign wave_i = use_ft2 ? ft2_wave_i : ft1_wave_i;
  assign wave_q = use_ft2 ? ft2_wave_q : ft1_wave_q;
  assign wave_last = (use_ft2 ? ft2_wave_last : ft1_wave_last) && advance_wave;
  assign wave_reject = use_ft2 ? ft2_wave_reject : ft1_wave_reject;
  sle_phy_tx_frame_chain #(
      .MULTIRATE(MULTIRATE),
      .RUNTIME_RETENTION(1),
      .DUAL_BANK(1)
  ) wave (
      .clk(clk),
      .rst(!resetn),
      .cancel(transport_cancel || use_ft2),
      .abort_run(producer_cancel),
      .retain_prepared(retain_prepared),
      .load_begin(load && !use_ft2),
      .load_bank(load_bank),
      .load_ready(ft1_wave_load_ready),
      .load_connect(connect),
      .load_length(length),
      .load_lid(lid),
      .load_white_seed(seed),
      .load_crc32(crc32),
      .load_crc_init(crc_init),
      .load_info(info),
      .s_valid(byte_valid),
      .s_ready(ft1_byte_ready),
      .s_byte(byte_data),
      .loaded(ft1_wave_loaded),
      .prepare(prepare && !use_ft2),
      .prepare_ready(ft1_wave_prepare_ready),
      .fire(fire && !use_ft2),
      .fire_rate(ft1_1m_16 ? 2'd0 : rate),
      .fire_bank(selected_bank),
      .fire_flip(selected_flip),
      .fire_ready(ft1_wave_fire_ready),
      .prepared(),
      .prepared_banks(ft1_banks),
      .busy(ft1_wave_busy),
      .done(),
      .m_valid(ft1_wave_valid),
      .m_ready(wave_ready && advance_wave),
      .m_i(ft1_wave_i),
      .m_q(ft1_wave_q),
      .m_last(ft1_wave_last),
      .m_index(),
      .frame_bit_count(),
      .config_reject(ft1_wave_reject),
      .reject_count()
  );
  if (FT2_ENABLE) begin : connection_ft2
    sle_phy_ft2_tx #(
        .LONG_4M(LONG_TX),
        .SEED_ON_FIRE(LONG_TX)
    ) transmitter (
        .rate(rate),
        .load_factory(ft2_factory),
        .load_pilot4(ft2_pilot4),
        .clk(clk),
        .rst(!resetn),
        .cancel(transport_cancel || !use_ft2),
        .abort_run(producer_cancel),
        .retain_prepared(retain_prepared),
        .load_begin(load && use_ft2),
        .load_bank(load_bank),
        .load_connect(connect),
        .load_crc32(crc32),
        .load_length(length),
        .load_lid(lid),
        .load_crc_init(crc_init[23:0]),
        .load_white_seed(seed),
        .load_info(info),
        .load_ready(ft2_wave_load_ready),
        .s_valid(byte_valid),
        .s_ready(ft2_byte_ready),
        .s_byte(byte_data),
        .loaded(ft2_wave_loaded),
        .prepare_ready(ft2_wave_prepare_ready),
        .prepare(prepare && use_ft2),
        .fire(fire && use_ft2),
        .fire_bank(selected_bank),
        .fire_flip(selected_flip),
        .prepared_banks(ft2_banks),
        .fire_ready(ft2_wave_fire_ready),
        .busy(ft2_wave_busy),
        .config_reject(ft2_wave_reject),
        .load_samples(ft2_samples),
        .m_valid(ft2_wave_valid),
        .m_ready(wave_ready),
        .m_i(ft2_wave_i),
        .m_q(ft2_wave_q),
        .m_last(ft2_wave_last)
    );
  end else begin : no_connection_ft2
    assign {ft2_wave_load_ready,ft2_byte_ready,ft2_wave_loaded,ft2_wave_prepare_ready,
            ft2_wave_fire_ready,ft2_banks,ft2_wave_busy,ft2_wave_valid,ft2_wave_i,
            ft2_wave_q,ft2_wave_last,ft2_wave_reject,ft2_samples} = 0;
  end
endmodule
