// SPDX-License-Identifier: AGPL-3.0-only
// Install a runtime FT1 context after broadcast checks or serial LID validation.
module sle_phy_ft1_rx_config #(
    parameter MULTIRATE = 0,
    parameter SINGLE_TRACK = 0
) (
    input wire clk,
    input wire rst,
    input wire cancel,
    input wire cfg_load,
    input wire [1:0] cfg_rate,
    input wire cfg_factory,
    input wire [6:0] cfg_seed,
    input wire cfg_connect,
    input wire [23:0] cfg_lid,
    input wire cfg_crc32,
    input wire [31:0] cfg_crc_init,
    output wire cfg_busy,
    output reg cfg_reject,
    output reg [2:0] cfg_error,
    output reg [31:0] cfg_reject_count,
    output reg active,
    output reg [6:0] seed,
    output reg connect_mode,
    output reg crc32_mode,
    output reg [31:0] crc_init,
    output reg [31:0] sync_word,
    output wire eight_sps,
    output wire access16
);
  wire control = rst || cancel || cfg_load;
  reg wide_symbols, access_at_16;
  assign access16  = MULTIRATE && access_at_16;
  assign eight_sps = MULTIRATE && wide_symbols;

  // Runtime LID BCH construction from G1 6.1.3.1, printed pp5-6/PDF13-14.
  // a_tilde=(lid<<2)|1, remainder=(a_tilde<<5) mod 0o45.
  // The m-sequence is fixed; the BCH division and sync validation are serial
  // setup work rather than a deep combinational path on cfg_load.
  function [30:0] fixed_mseq;
    input unused;
    reg [4:0] r;
    integer n;
    begin
      r = 5'b11111;
      for (n = 0; n < 31; n = n + 1) begin
        fixed_mseq[n] = r[4];
        r = {r[3:0], r[1] ^ r[4]};
      end
    end
  endfunction
  localparam [30:0] MSEQ = fixed_mseq(1'b0);
  localparam [1:0] CFG_IDLE = 0, CFG_BCH = 1, CFG_PACK = 2, CFG_CHECK = 3;
  reg [1:0] cfg_state;
  reg [4:0] bch_remainder;
  reg [25:0] information;
  wire bch_feedback = information[25] ^ bch_remainder[4];
  reg [4:0] cfg_index;
  reg [2:0] run_length;
  reg previous_bit, pattern_bad;
  reg [5:0] transitions;
  wire scan_bit = sync_word[cfg_index];
  wire run_bad = cfg_index != 0 && scan_bit == previous_bit && run_length >= 6;
  wire [5:0] next_transitions = transitions +
        ((cfg_index != 0 && scan_bit != previous_bit) ? 6'd1 : 6'd0);
  assign cfg_busy = cfg_state != CFG_IDLE && !control;

  always @(posedge clk) begin
    if (rst) cfg_reject_count <= 0;
    else if (cfg_reject && cfg_reject_count != 32'hffffffff)
      cfg_reject_count <= cfg_reject_count + 1'b1;
    if (rst || cancel) begin
      active <= 0;
      seed <= 0;
      connect_mode <= 0;
      wide_symbols <= 0;
      access_at_16 <= 0;
      crc32_mode <= 0;
      sync_word <= 0;
      crc_init <= 0;
      cfg_reject <= 0;
      cfg_error <= 0;
      cfg_state <= CFG_IDLE;
      bch_remainder <= 0;
      information <= 0;
      cfg_index <= 0;
      run_length <= 0;
      previous_bit <= 0;
      pattern_bad <= 0;
      transitions <= 0;
    end else begin
      cfg_reject <= 0;
      if (cfg_load) begin
        // A new load aborts every previous context, including setup.
        active <= 0;
        seed <= cfg_seed;
        connect_mode <= cfg_connect;
        crc32_mode <= cfg_crc32;
        crc_init <= cfg_crc32 ? cfg_crc_init : {8'd0, cfg_crc_init[23:0]};
        cfg_error <= 0;
        cfg_state <= CFG_IDLE;
        wide_symbols <= MULTIRATE && cfg_rate == 1;
        access_at_16 <= MULTIRATE && cfg_rate == 3;
        if (MULTIRATE && (cfg_factory || (cfg_rate == 3 && cfg_crc32) || (SINGLE_TRACK && cfg_rate != 0))) begin
          cfg_error  <= 3'd4;
          cfg_reject <= 1;
        end else if (!cfg_connect) begin
          if (cfg_lid != 24'hffffff || cfg_crc32 || cfg_crc_init != 32'h00555555) begin
            cfg_error  <= 3'd1;  // contradictory broadcast context
            cfg_reject <= 1;
          end else begin
            sync_word <= 32'h5a2bda62;
            active <= 1;
          end
        end else if (cfg_lid == 24'hffffff) begin
          cfg_error  <= 3'd2;  // connection sync cannot be broadcast sync
          cfg_reject <= 1;
        end else begin
          information <= {cfg_lid, 2'b01};
          bch_remainder <= 0;
          cfg_index <= 0;
          cfg_state <= CFG_BCH;
        end
      end else
        case (cfg_state)
          CFG_BCH: begin
            // Feed MSB first modulo x^5 + x^2 + 1. After 26 rotations
            // information is back in its original order for CFG_PACK.
            information   <= {information[24:0], information[25]};
            bch_remainder <= {bch_remainder[3:0], 1'b0} ^ ({5{bch_feedback}} & 5'h05);
            if (cfg_index == 25) cfg_state <= CFG_PACK;
            else cfg_index <= cfg_index + 1'b1;
          end
          CFG_PACK: begin
            sync_word <= {1'b0, ({bch_remainder, information} ^ MSEQ)};
            cfg_index <= 0;
            run_length <= 0;
            previous_bit <= 0;
            pattern_bad <= 0;
            transitions <= 0;
            cfg_state <= CFG_CHECK;
          end
          CFG_CHECK: begin
            previous_bit <= scan_bit;
            transitions  <= next_transitions;
            pattern_bad  <= pattern_bad || run_bad;
            if (cfg_index == 0 || scan_bit != previous_bit) run_length <= 1;
            else if (run_length < 7) run_length <= run_length + 1'b1;
            if (cfg_index == 31) begin
              cfg_state <= CFG_IDLE;
              if (pattern_bad || run_bad || next_transitions >= 26) begin
                cfg_reject <= 1;
                cfg_error  <= 3'd3;  // forbidden run or transition count
              end else active <= 1;
            end else cfg_index <= cfg_index + 1'b1;
          end
          default: cfg_state <= CFG_IDLE;
        endcase
    end
  end
endmodule
