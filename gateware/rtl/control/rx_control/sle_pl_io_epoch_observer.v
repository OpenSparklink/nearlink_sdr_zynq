// SPDX-License-Identifier: AGPL-3.0-only
// Epoch, sample count and fault state in the AD9361 sample clock domain.
module sle_pl_io_epoch_observer (
    input wire l_clk,
    input wire resetn,
    input wire profile_supported,
    input wire input_alignment_valid,
    input wire sample_pair_valid,
    input wire input_error,
    input wire epoch_load,
    input wire [63:0] epoch_value,
    input wire [63:0] epoch_base,
    output wire anchored,
    output reg [63:0] anchored_base,
    output wire anchored_load,
    input wire flush_req,
    input wire isolated,
    output reg flush_ack,
    output reg fault,
    output reg [7:0] fault_reason,
    output reg epoch_valid,
    output reg [63:0] epoch,
    output reg [63:0] source_samples
);
  // Fault reasons: profile, alignment/input, counters, epoch and flush.
  assign anchored = epoch_valid;
  wire epoch_reject = sample_pair_valid || fault || !profile_supported || !input_alignment_valid ||
                      !(epoch_value > epoch) || (&epoch_base);
  assign anchored_load = resetn && !flush_req && epoch_load && !epoch_reject;
  // The pair counter starts at zero and stops on the first exhausted identity.
  wire identity_bad = sample_pair_valid && source_samples[63:1] == ~anchored_base[63:1];
  wire counter_exhausted = sample_pair_valid && (&source_samples[63:10]) &&
                          (source_samples[9:1] == 0 || (&source_samples[9:1]));
  wire observation_bad = !profile_supported || !input_alignment_valid || input_error ||
                         identity_bad || counter_exhausted;
  wire flush_accepted = flush_req && isolated;

  always @(posedge l_clk) begin
    if (!resetn) begin
      flush_ack <= 0;
      fault <= 0;
      fault_reason <= 0;
      epoch_valid <= 0;
      epoch <= 0;
      anchored_base <= 0;
      source_samples <= 0;
    end else begin
      flush_ack <= flush_accepted;
      if (flush_accepted) begin
        epoch_valid <= 0;
      end else if (flush_req) begin
        fault <= 1;
        fault_reason <= 5;
        epoch_valid <= 0;
      end else if (epoch_load) begin
        if (epoch_reject) begin
          fault <= 1;
          fault_reason <= 4;
          epoch_valid <= 0;
        end else begin
          epoch <= epoch_value;
          epoch_valid <= 1;
          anchored_base <= epoch_base;
          source_samples <= 0;
        end
      end else if (!fault && epoch_valid) begin
        if (observation_bad) begin
          fault <= 1;
          fault_reason <= !profile_supported ? 1 :
              (!input_alignment_valid || input_error || identity_bad) ? 2 : 3;
          epoch_valid <= 0;
        end else if (sample_pair_valid) source_samples <= source_samples + 64'd2;
      end
    end
  end

endmodule
