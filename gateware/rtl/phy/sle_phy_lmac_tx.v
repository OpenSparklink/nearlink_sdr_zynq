// SPDX-License-Identifier: AGPL-3.0-only
// Single shared connection TX chain. The controller holds the event descriptor
// through retirement; the executor holds each return bundle across its toggle.
module sle_phy_lmac_tx #(
    parameter integer LONG_TX = 0,
    parameter integer MULTIRATE  = 0,
    parameter integer FT2_ENABLE = 0
) (
    input wire [1:0] rate,
    input wire ft2,
    ft2_factory,
    ft2_pilot4,
    // Controller clock: one immutable candidate per bank.
    input wire clk,
    input wire resetn,
    input wire enabled,
    input wire cancel,
    input wire load,
    input wire load_bank,
    input wire prepare,
    input wire fire,
    input wire reply,
    input wire permit,
    input wire retain_prepared,
    input wire connect,
    input wire lmac_mode,
    input wire [15:0] frame_tag,
    input wire [15:0] epoch_tag,
    input wire [15:0] job_tag,
    input wire [15:0] event_epoch_src,
    input wire [31:0] event_base_src,
    input wire [31:0] target32,
    input wire [31:0] origin32,
    input wire [31:0] event_end32,
    input wire [31:0] rx_lo32,
    input wire [31:0] rx_hi32,
    input wire [10:0] length,
    input wire [23:0] lid,
    input wire [6:0] seed,
    input wire [19:0] info,
    input wire crc32,
    input wire peer_crc32,
    input wire e_bit,
    input wire peer_nesn,
    input wire allow_self,
    input wire mode_slot,
    input wire [31:0] crc_init,
    input wire [15:0] ifs,
    input wire [15:0] slot,
    input wire [15:0] pre,
    input wire signed [31:0] comp,
    input wire byte_valid,
    input wire [7:0] byte_data,
    input wire launch_valid,
    input wire launch_bank,
    input wire launch_empty,
    input wire launch_flip,
    input wire [15:0] launch_frame,
    output wire load_ready,
    output wire byte_ready,
    output wire loaded,
    output wire prepare_ready,
    output wire prepared,
    output wire reject,
    output wire quiet,
    output reg result_valid,
    output reg taken,
    output reg completed_long_reply,
    output reg [7:0] result_code,
    output wire unknown,
    output wire tx_launch_idle,
    output wire tx_transport_idle,

    // DAC clock: now32 is relative to source_base32; take stamps are absolute.
    input wire dac_clk,
    input wire dac_tick,
    input wire profile_ok,
    input wire now_valid,
    input wire absolute_valid,
    input wire epoch_valid,
    input wire [31:0] now32,
    input wire [31:0] absolute_now32,
    input wire [31:0] source_base32,
    input wire [15:0] source_epoch_tag,
    input wire tx_fence_src,
    input wire other_take,
    input wire reservation_enable,
    input wire [3:0] reply_token,
    // Same owner signals as the full engine. The launch snapshot already
    // includes the owner's choice and NESN flip; reply decisions use exec_fire_*.
    input wire current_bank,
    input wire [1:0] prepared_nesn,
    output wire rx_groups_drained,
    output wire signed [15:0] dac_i,
    output wire signed [15:0] dac_q,
    output wire dac_take,
    output wire dac_last,
    output wire dac_active,
    output wire dac_expect_sample,
    output wire [16:0] dac_index,
    output wire frame_take_valid,
    output wire [15:0] frame_take_id,
    output reg [31:0] first_take32,
    output reg [31:0] last_take32,

    // DAC-clock executor seam. Capture the arm bundle on exec_arm_load.
    output wire exec_arm_load,
    output wire exec_arm_cancel,
    output wire [15:0] exec_arm_epoch,
    output wire [31:0] exec_arm_win_lo32,
    output wire [31:0] exec_arm_win_hi32,
    output wire exec_arm_mode_slot,
    output wire [15:0] exec_arm_ifs,
    output wire [15:0] exec_arm_slot,
    output wire [15:0] exec_arm_pre,
    output wire signed [31:0] exec_arm_comp,
    output wire exec_arm_crc32,
    output wire exec_arm_e,
    output wire exec_arm_peer_nesn,
    output wire exec_arm_allow_self,
    output wire exec_lmac_enable,
    output wire [3:0] exec_arm_token,
    output wire [7:0] exec_arm_tag,
    output wire exec_tx_reply_busy,
    output wire exec_tx_reply_take,
    output wire exec_tx_other_take,
    output wire exec_dac_profile_ok,
    input wire exec_fire_toggle,
    input wire exec_fire_flip,
    input wire exec_fire_bank,
    input wire [31:0] exec_fire_time32,
    input wire [7:0] exec_fire_tag,
    input wire exec_done_toggle,
    input wire [3:0] exec_done_code,
    input wire [7:0] exec_done_tag,
    input wire exec_rx_groups_drained
);
  localparam [2:0] TX_IDLE = 0, TX_WAIT_REPLY = 1, TX_SELECT = 2, TX_START = 3, TX_STREAM = 4;
  reg [2:0] launch_state;
  wire event_active = launch_state != TX_IDLE;
  reg selected_bank, selected_flip;
  reg [31:0] selected_target;
  reg [15:0] bank_id[0:1];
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
  reg [1:0] bank_empty;
  reg arm_toggle, stop_toggle;
  reg [7:0] arm_tag;
  // The FIFO sink and executor use one synchronized DAC reset release.
  wire dac_resetn;
  reg permit_launch_cpu;
  always @(posedge clk)
    if (!resetn) permit_launch_cpu <= 0;
    else permit_launch_cpu <= permit && !cancel;
  reg lmac_mode_cpu;
  always @(posedge clk)
    if (!resetn) lmac_mode_cpu <= 0;
    else lmac_mode_cpu <= lmac_mode;
  (* ASYNC_REG = "TRUE" *) reg [1:0] mode_sync, permit_sync, lmac_mode_sync;
  (* ASYNC_REG = "TRUE" *) reg [2:0] arm_sync, stop_sync, fire_sync, done_sync;
  wire wave_load_ready, wave_loaded, wave_prepare_ready, wave_fire_ready, wave_busy, wave_reject;
  reg load_ready_q, loaded_q;
  reg now_valid_dac;
  always @(posedge dac_clk)
    if (!dac_resetn) now_valid_dac <= 0;
    else now_valid_dac <= now_valid;
  (* ASYNC_REG = "TRUE" *) reg [1:0] rx_ready_sync;
  wire wave_valid, wave_ready, wave_last;
  wire signed [15:0] wave_i, wave_q;
  wire [1:0] banks;
  wire bridge_ready, bridge_busy, producer_cancel, bridge_reject, bridge_result, bridge_flush;
  wire [3:0] bridge_code;
  wire [16:0] bridge_count;
  // Hold the selected bank and its gated start through the sink receipt.
  // A successful long reply can retire only after the inclusive RX window.
  reg [1:0] long_bank;
  reg [31:0] selected_end;
  reg past_rx;
  always @(posedge clk) begin
    selected_end <= selected_target + {15'd0, bank_samples[selected_bank]};
    past_rx <= $signed(selected_end - rx_hi32) > 0;
  end
  wire raw_frame_take;
  wire transport_cancel = cancel || !enabled;
  // The physical DAC FIFO consumes every 16 MS/s request. Hold the legacy
  // modulator word on its ready/valid interface until four FIFO writes land.
  reg [1:0] repeat_index;
  wire advance_wave = !ft1_1m_16 || &repeat_index;
  always @(posedge clk) begin
    if (!resetn || transport_cancel || producer_cancel || !wave_valid) repeat_index <= 0;
    else if (wave_ready) repeat_index <= repeat_index + 1'b1;
  end
  // The caller schedules within a half-period. Unsigned offsets from the
  // same origin then order the complete frame even across counter wrap.
  wire [31:0] window_span = event_end32 - origin32;
  wire [31:0] start_offset = selected_target - origin32;
  wire [31:0] remaining = event_end32 - selected_target;
  wire fits_window = !window_span[31] && start_offset <= window_span &&
        {15'd0, bank_samples[selected_bank]} <= remaining;
  wire job_pulse = launch_state == TX_SELECT && !transport_cancel && permit &&
        fits_window && bridge_ready && wave_fire_ready;
  wire fire_pulse = launch_state == TX_START && !transport_cancel && bridge_busy && !bridge_reject;
  reg descriptor_identity_src;
  wire source_identity = epoch_valid && now_valid && absolute_valid && descriptor_identity_src;
  (* ASYNC_REG = "TRUE" *) reg [1:0] tx_idle_sync, fire_retired_sync;
  (* ASYNC_REG = "TRUE" *) reg [1:0] tx_fence_sync, fence_req_sync, fence_ack_sync;
  reg fire_retired_cpu, fence_req_src, fence_seen_src, fence_ack_cpu, tx_idle_cpu;
  // Do not use quiet/event_active here: WAIT_REPLY may depend on source
  // closure. Only a selected launch or physical transport owes future takes.
  assign tx_transport_idle = !bridge_busy && bridge_flush && !wave_busy &&
        !wave_valid && !job_pulse && !fire_pulse;
  assign tx_launch_idle = !(event_active && launch_state != TX_WAIT_REPLY) &&
        !(fire && enabled && !cancel) && tx_transport_idle;
  always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
      tx_idle_cpu <= 0;
      tx_fence_sync <= 0;
      fence_req_sync <= 0;
      fence_ack_cpu <= 0;
      fire_retired_cpu <= 0;
    end else begin
      tx_idle_cpu <= tx_launch_idle;
      tx_fence_sync <= {tx_fence_sync[0], tx_fence_src};
      fence_req_sync <= {fence_req_sync[0], fence_req_src};
      if (tx_fence_sync[1] && tx_launch_idle) fence_ack_cpu <= fence_req_sync[1];
      // FIRED is retained executor history. Echo its toggle only after
      // the CPU event and actual bridge stop/flush have retired, including
      // a canceled fire which arrived after the CPU stopped the event.
      if (!event_active && tx_transport_idle) fire_retired_cpu <= fire_sync[2];
    end
  end
  always @(posedge dac_clk or negedge dac_resetn) begin
    if (!dac_resetn) begin
      tx_idle_sync <= 0;
      fire_retired_sync <= 0;
      fence_ack_sync <= 0;
      fence_req_src <= 0;
      fence_seen_src <= 0;
    end else begin
      tx_idle_sync <= {tx_idle_sync[0], tx_idle_cpu};
      fire_retired_sync <= {fire_retired_sync[0], fire_retired_cpu};
      fence_ack_sync <= {fence_ack_sync[0], fence_ack_cpu};
      fence_seen_src <= tx_fence_src;
      if (tx_fence_src && !fence_seen_src) fence_req_src <= ~fence_req_src;
    end
  end
  // The local fire toggle closes the CDC blind spot on the DECIDE/FIRED
  // edge. A fresh fence round trip covers an unseen CPU TX_ONLY/TX_FIRST_RX
  // launch. Current DAC take wins over any returned idle/retirement status.
  assign rx_groups_drained = dac_resetn && exec_rx_groups_drained &&
        tx_idle_sync[1] && exec_fire_toggle == fire_retired_sync[1] && !dac_active && !dac_take &&
        (!tx_fence_src || (fence_seen_src && fence_ack_sync[1] == fence_req_src));
  // Registered status breaks the inter-IP ready/load/loaded/prepare chain.
  // Clear old loaded status on each LOAD/PREPARE, including empty frames.
  always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
      load_ready_q <= 0;
      loaded_q <= 0;
      rx_ready_sync <= 0;
    end else begin
      rx_ready_sync <= {rx_ready_sync[0], now_valid_dac};
      load_ready_q <= enabled && !cancel && !event_active && !bridge_busy && wave_load_ready;
      loaded_q <= !transport_cancel && !load && !prepare && wave_loaded && wave_prepare_ready;
    end
  end
  assign load_ready = load_ready_q;
  assign loaded = loaded_q;
  assign prepare_ready = loaded_q;
  // EVENT reservation also configures the RX seed. A sealed TX bank alone
  // is not PREPARED while that source-domain PHY configuration is busy.
  assign prepared = enabled && banks[load_bank] && !wave_busy && rx_ready_sync[1];
  assign quiet = !event_active && !bridge_busy && !wave_busy && bridge_flush;
  assign reject = bridge_reject || wave_reject;
  assign frame_take_valid = raw_frame_take && frame_take_id != 0;
  always @(posedge dac_clk) begin
    if (dac_take && dac_index == 0) first_take32 <= absolute_now32;
    if (dac_take) last_take32 <= absolute_now32;
  end
  always @(posedge dac_clk or negedge dac_resetn) begin
    if (!dac_resetn) begin
      descriptor_identity_src <= 0;
      mode_sync <= 0;
      permit_sync <= 0;
      lmac_mode_sync <= 0;
      arm_sync <= 0;
      stop_sync <= 0;
    end else begin
      descriptor_identity_src <= source_epoch_tag == event_epoch_src && source_base32 == event_base_src;
      mode_sync <= {mode_sync[0], enabled};
      permit_sync <= {permit_sync[0], permit_launch_cpu};
      lmac_mode_sync <= {lmac_mode_sync[0], lmac_mode_cpu};
      arm_sync <= {arm_sync[1:0], arm_toggle};
      stop_sync <= {stop_sync[1:0], stop_toggle};
    end
  end

  assign exec_arm_load = (arm_sync[2] != arm_sync[1]) && mode_sync[1] && reservation_enable;
  assign exec_arm_cancel = stop_sync[2] != stop_sync[1];
  assign exec_arm_epoch = event_epoch_src;
  assign exec_arm_win_lo32 = rx_lo32;
  assign exec_arm_win_hi32 = rx_hi32;
  assign exec_arm_mode_slot = mode_slot;
  assign exec_arm_ifs = ifs;
  assign exec_arm_slot = slot;
  assign exec_arm_pre = pre;
  assign exec_arm_comp = comp;
  assign exec_arm_crc32 = peer_crc32;
  assign exec_arm_e = e_bit;
  assign exec_arm_peer_nesn = peer_nesn;
  assign exec_arm_allow_self = allow_self;
  assign exec_arm_tag = arm_tag;
  assign exec_arm_token = reply_token;
  assign exec_lmac_enable = mode_sync[1] && lmac_mode_sync[1];
  assign exec_tx_reply_busy = dac_active;
  assign exec_tx_reply_take = dac_take;
  assign exec_tx_other_take = other_take;
  assign exec_dac_profile_ok = profile_ok;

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
  wire [16:0] ft2_samples;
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
  assign wave_last = use_ft2 ? ft2_wave_last : ft1_wave_last;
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
      .load_begin(load && load_ready && !use_ft2),
      .load_bank(load_bank),
      .load_ready(ft1_wave_load_ready),
      .load_connect(connect),
      .load_length(length),
      .load_lid(lid),
      .load_white_seed(seed),
      .load_crc32(crc32),
      .load_crc_init(crc_init),
      .load_info(info),
      .s_valid(byte_valid && enabled),
      .s_ready(ft1_byte_ready),
      .s_byte(byte_data),
      .loaded(ft1_wave_loaded),
      .prepare(prepare && enabled && !use_ft2),
      .prepare_ready(ft1_wave_prepare_ready),
      .fire(fire_pulse && !use_ft2),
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
        .load_begin(load && load_ready && use_ft2),
        .load_bank(load_bank),
        .load_connect(connect),
        .load_crc32(crc32),
        .load_length(length),
        .load_lid(lid),
        .load_crc_init(crc_init[23:0]),
        .load_white_seed(seed),
        .load_info(info),
        .load_ready(ft2_wave_load_ready),
        .s_valid(byte_valid && enabled),
        .s_ready(ft2_byte_ready),
        .s_byte(byte_data),
        .loaded(ft2_wave_loaded),
        .prepare_ready(ft2_wave_prepare_ready),
        .prepare(prepare && enabled && use_ft2),
        .fire(fire_pulse && use_ft2),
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
  sle_phy_dac_stream #(
      .TIME_WIDTH(32),
      .ID_WIDTH  (16),
      .FRAME_TAG (1)
  ) bridge (
      .s_clk(clk),
      .dac_clk(dac_clk),
      .resetn(resetn),
      .dac_resetn(dac_resetn),
      .job_begin(job_pulse),
      .job_ready(bridge_ready),
      .job_epoch(epoch_tag),
      .job_id(job_tag),
      .job_frame_id((lmac_mode && !bank_empty[selected_bank]) ? bank_id[selected_bank] : 16'd0),
      .job_samples(bank_samples[selected_bank]),
      .source_profile_ok(enabled && permit),
      .job_gate(1'b1),
      .job_gate_time(selected_target),
      .now(now32),
      .now_valid(now_valid),
      .result_first_time(),
      .first_time_d(),
      .cancel(transport_cancel),
      .producer_cancel(producer_cancel),
      .job_reject(bridge_reject),
      .s_valid(wave_valid),
      .s_ready(wave_ready),
      .s_i(wave_i),
      .s_q(wave_q),
      .s_last(wave_last && advance_wave),
      .busy(bridge_busy),
      .done(),
      .result_valid(bridge_result),
      .result_code(bridge_code),
      .result_epoch(),
      .result_job_id(),
      .result_samples(bridge_count),
      .source_samples(),
      .source_last_accepted(),
      .sink_ack(),
      .flush_complete(bridge_flush),
      .unknown(unknown),
      .dac_tick(dac_tick),
      .dac_profile_ok(profile_ok && source_identity && permit_sync[1]),
      .dac_i(dac_i),
      .dac_q(dac_q),
      .dac_take(dac_take),
      .dac_last(dac_last),
      .dac_index(dac_index),
      .dac_active(dac_active),
      .dac_expect_sample(dac_expect_sample),
      .dac_running(),
      .dac_starting(),
      .sink_samples(),
      .sink_last_consumed(),
      .sink_epoch(),
      .sink_job_id(),
      .frame_take_valid(raw_frame_take),
      .frame_take_id(frame_take_id)
  );
  always @(posedge clk or negedge resetn) begin
    if (!resetn) begin
      launch_state <= TX_IDLE;
      selected_bank <= 0;
      selected_flip <= 0;
      selected_target <= 0;
      arm_tag <= 0;
      arm_toggle <= 0;
      stop_toggle <= 0;
      fire_sync <= 0;
      done_sync <= 0;
      result_valid <= 0;
      result_code <= 0;
      taken <= 0;
      completed_long_reply <= 0;
      long_bank <= 0;
      bank_id[0] <= 0;
      bank_id[1] <= 0;
      bank_samples[0] <= 0;
      bank_samples[1] <= 0;
      ft2_samples_pending <= 0;
      ft2_samples_bank <= 0;
      bank_empty <= 3;
    end else begin
      fire_sync <= {fire_sync[1:0], exec_fire_toggle};
      done_sync <= {done_sync[1:0], exec_done_toggle};
      // The FT2 layout result is registered at LOAD, well before PREPARE
      // seals the bank. Keep the count associated with that LOAD's bank.
      ft2_samples_pending <= 0;
      if (ft2_samples_pending) bank_samples[ft2_samples_bank] <= ft2_samples;
      if (load && load_ready && !transport_cancel) begin
        long_bank[load_bank] <= LONG_TX && use_ft2 && connect && !ft2_factory &&
            rate == 2 && !ft2_pilot4 && length > 255;
        bank_id[load_bank] <= frame_tag;
        bank_empty[load_bank] <= connect && length == 0;
        if (use_ft2) begin
          ft2_samples_pending <= 1;
          ft2_samples_bank <= load_bank;
        end else bank_samples[load_bank] <= waveform_samples;
        result_valid <= 0;
        taken <= 0;
      end
      completed_long_reply <= 0;
      if (transport_cancel) begin
        if (event_active) stop_toggle <= ~stop_toggle;
        launch_state <= TX_IDLE;
      end else
        case (launch_state)
          TX_IDLE:
          if (fire) begin
            result_valid <= 0;
            taken <= 0;
            if (tx_fence_sync[1]) begin
              result_valid <= 1;
              result_code  <= 8'd18;
            end else if (reply) begin
              arm_tag <= arm_tag + 1'b1;
              arm_toggle <= ~arm_toggle;
              launch_state <= TX_WAIT_REPLY;
            end else if (!lmac_mode && banks[launch_bank]) begin
              selected_bank <= launch_bank;
              selected_flip <= 1'b0;
              selected_target <= target32;
              launch_state <= TX_SELECT;
            end else if (lmac_mode && launch_valid && banks[launch_bank] &&
                        bank_id[launch_bank] == launch_frame && bank_empty[launch_bank] == launch_empty) begin
              selected_bank <= launch_bank;
              selected_flip <= launch_flip;
              selected_target <= target32;
              launch_state <= TX_SELECT;
            end else begin
              result_valid <= 1;
              result_code  <= 8'd18;
            end
          end
          TX_WAIT_REPLY: begin
            if (fire_sync[2] != fire_sync[1] && exec_fire_tag == arm_tag) begin
              selected_bank <= exec_fire_bank;
              selected_flip <= exec_fire_flip;
              selected_target <= exec_fire_time32;
              launch_state <= TX_SELECT;
            end else if (done_sync[2] != done_sync[1] && exec_done_tag == arm_tag) begin
              result_valid <= 1;
              result_code  <= 8'd32 + {4'd0, exec_done_code};
              launch_state <= TX_IDLE;
            end
          end
          TX_SELECT: begin
            if (!permit || !fits_window || !banks[selected_bank]) begin
              result_valid <= 1;
              result_code  <= !banks[selected_bank] ? 8'd18 : 8'd9;
              launch_state <= TX_IDLE;
            end else if (job_pulse) launch_state <= TX_START;
          end
          TX_START: begin
            if (bridge_reject) begin
              result_valid <= 1;
              result_code  <= 8'd18;
              launch_state <= TX_IDLE;
            end else launch_state <= TX_STREAM;
          end
          TX_STREAM:
          if (bridge_result) begin
            result_valid <= 1;
            result_code <= {4'd0, bridge_code};
            taken <= bridge_count != 0;
            completed_long_reply <= reply && lmac_mode && long_bank[selected_bank] &&
                past_rx && bridge_code == 0 && bridge_count == bank_samples[selected_bank];
            launch_state <= TX_IDLE;
          end
          default: launch_state <= TX_IDLE;
        endcase
    end
  end
endmodule
