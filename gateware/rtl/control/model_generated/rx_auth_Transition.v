// SPDX-License-Identifier: AGPL-3.0-only
// Compute the next state and actions for RX packet authentication.

`timescale 1 ns / 1 ns

module rx_auth_Transition (
    state,
    request,
    granted,
    load_ready,
    start_ready,
    last_wire,
    finish_ready,
    result_valid,
    auth_ready,
    auth_ok,
    last_plain,
    owner_done,
    quiet,
    abort,
    next,
    action
);


  input [7:0] state;  // uint8
  input request;
  input granted;
  input load_ready;
  input start_ready;
  input last_wire;
  input finish_ready;
  input result_valid;
  input auth_ready;
  input auth_ok;
  input last_plain;
  input owner_done;
  input quiet;
  input abort;
  output [7:0] next;  // uint8
  output [15:0] action;  // uint16


  reg [7:0] next_1;  // uint8
  reg [15:0] action_1;  // uint16
  reg [15:0] action_2;  // uint16
  reg signed [31:0] action_0;  // int32
  reg signed [31:0] action_1_1;  // int32
  reg signed [31:0] action_2_1;  // int32
  reg signed [31:0] action_3;  // int32
  reg signed [31:0] action_4;  // int32
  reg signed [31:0] action_5;  // int32
  reg signed [31:0] action_6;  // int32
  reg signed [31:0] action_7;  // int32
  reg signed [31:0] action_8;  // int32
  reg signed [31:0] action_9;  // int32
  reg signed [31:0] action_10;  // int32
  reg signed [31:0] t_0;  // int32
  reg signed [31:0] t_1;  // int32
  reg signed [31:0] t_2;  // int32
  reg signed [31:0] t_3;  // int32
  reg signed [31:0] t_4;  // int32
  reg signed [31:0] t_5;  // int32
  reg signed [31:0] t_6;  // int32
  reg signed [31:0] t_7;  // int32
  reg signed [31:0] t_8;  // int32
  reg signed [31:0] t_9;  // int32
  reg signed [31:0] t_10;  // int32


  always @(abort, auth_ok, auth_ready, finish_ready, granted, last_plain, last_wire,
       load_ready, owner_done, quiet, request, result_valid, start_ready,
       state) begin
    action_0 = 32'sd0;
    action_1_1 = 32'sd0;
    action_2_1 = 32'sd0;
    action_3 = 32'sd0;
    action_4 = 32'sd0;
    action_5 = 32'sd0;
    action_6 = 32'sd0;
    action_7 = 32'sd0;
    action_8 = 32'sd0;
    action_9 = 32'sd0;
    action_10 = 32'sd0;
    t_0 = 32'sd0;
    t_1 = 32'sd0;
    t_2 = 32'sd0;
    t_3 = 32'sd0;
    t_4 = 32'sd0;
    t_5 = 32'sd0;
    t_6 = 32'sd0;
    t_7 = 32'sd0;
    t_8 = 32'sd0;
    t_9 = 32'sd0;
    t_10 = 32'sd0;
    // SPDX-License-Identifier: AGPL-3.0-only
    // Actual CCM result, private-copy and owner edges drive this sequencer.
    // bit0 lease, 1 load, 2 start, 3 wire, 4 finish, 5 wait result,
    // 6 owner auth, 7 private copy, 8 owner commit, 9 drain, 10 release, 11 busy.
    next_1 = state;
    action_2 = 16'd0;
    if (state != 8'd0) begin
      action_2 = 16'd2048;
    end
    case (state)
      8'd0: begin
        if (request) begin
          next_1 = 8'd1;
        end
      end
      8'd1: begin
        t_10 = {16'b0, action_2};
        action_0 = t_10 | 32'sd1;
        action_2 = action_0[15:0];
        if (granted) begin
          next_1 = 8'd2;
        end
      end
      8'd2: begin
        t_9 = {16'b0, action_2};
        action_1_1 = t_9 | 32'sd2;
        action_2 = action_1_1[15:0];
        if (load_ready) begin
          next_1 = 8'd3;
        end
      end
      8'd3: begin
        t_8 = {16'b0, action_2};
        action_2_1 = t_8 | 32'sd4;
        action_2 = action_2_1[15:0];
        if (start_ready) begin
          next_1 = 8'd4;
        end
      end
      8'd4: begin
        t_7 = {16'b0, action_2};
        action_3 = t_7 | 32'sd8;
        action_2 = action_3[15:0];
        if (last_wire) begin
          next_1 = 8'd5;
        end
      end
      8'd5: begin
        t_6 = {16'b0, action_2};
        action_4 = t_6 | 32'sd16;
        action_2 = action_4[15:0];
        if (finish_ready) begin
          next_1 = 8'd6;
        end
      end
      8'd6: begin
        t_5 = {16'b0, action_2};
        action_5 = t_5 | 32'sd32;
        action_2 = action_5[15:0];
        if (result_valid) begin
          next_1 = 8'd7;
        end
      end
      8'd7: begin
        t_4 = {16'b0, action_2};
        action_6 = t_4 | 32'sd64;
        action_2 = action_6[15:0];
        if (auth_ready) begin
          if (auth_ok) begin
            next_1 = 8'd8;
          end else begin
            next_1 = 8'd9;
          end
        end
      end
      8'd8: begin
        t_3 = {16'b0, action_2};
        action_7 = t_3 | 32'sd128;
        action_2 = action_7[15:0];
        if (last_plain) begin
          next_1 = 8'd9;
        end
      end
      8'd9: begin
        t_2 = {16'b0, action_2};
        action_8 = t_2 | 32'sd256;
        action_2 = action_8[15:0];
        if (owner_done) begin
          next_1 = 8'd10;
        end
      end
      8'd10: begin
        t_1 = {16'b0, action_2};
        action_9 = t_1 | 32'sd512;
        action_2 = action_9[15:0];
        if ((!granted) || quiet) begin
          next_1 = 8'd11;
        end
      end
      8'd11: begin
        t_0 = {16'b0, action_2};
        action_10 = t_0 | 32'sd1024;
        action_2 = action_10[15:0];
        if (!granted) begin
          next_1 = 8'd0;
        end
      end
      default: begin
        next_1 = 8'd10;
      end
    endcase
    if ((abort && (state != 8'd0)) && (state < 8'd10)) begin
      next_1 = 8'd10;
    end
    action_1 = action_2;
  end

  assign next   = next_1;

  assign action = action_1;

endmodule  // rx_auth_Transition
