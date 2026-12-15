// SPDX-License-Identifier: AGPL-3.0-only
// FT2 3/4, CRC24A, Tables 20 and 24. With 1..255 wire octets, B is a
// multiple of 8 and at most one full N1024 block is present.
module sle_phy_ft2_layout (
    input wire [7:0] length,
    output wire n1024,
    output wire [1:0] n512,
    n256,
    n128,
    n64,
    output wire [11:0] coded_bits
);
  wire [11:0] b = {1'b0, length, 3'b0} + 12'd24;
  assign n1024 = b > 1440;
  wire [10:0] remaining = n1024 ? b - 768 : b;
  reg  [ 5:0] counts;
  // Select the information capacity before subtracting the tail once.
  reg [10:0] capacity;
  wire [10:0] tail = remaining - capacity;
  always @* begin
    if (remaining <= 96) begin
      counts = 6'b00_00_00;
      capacity = 11'd0;
    end else if (remaining <= 192) begin
      counts = 6'b00_00_01;
      capacity = 11'd90;
    end else if (remaining <= 288) begin
      counts = 6'b00_00_10;
      capacity = 11'd180;
    end else if (remaining <= 384) begin
      counts = 6'b00_01_01;
      capacity = 11'd279;
    end else if (remaining <= 480) begin
      counts = 6'b00_01_10;
      capacity = 11'd369;
    end else if (remaining <= 576) begin
      counts = 6'b00_10_01;
      capacity = 11'd468;
    end else if (remaining <= 672) begin
      counts = 6'b00_10_10;
      capacity = 11'd558;
    end else if (remaining <= 768) begin
      counts = 6'b01_01_01;
      capacity = 11'd661;
    end else if (remaining <= 864) begin
      counts = 6'b01_01_10;
      capacity = 11'd751;
    end else if (remaining <= 960) begin
      counts = 6'b01_10_01;
      capacity = 11'd850;
    end else if (remaining <= 1056) begin
      counts = 6'b01_10_10;
      capacity = 11'd940;
    end else if (remaining <= 1152) begin
      counts = 6'b10_01_01;
      capacity = 11'd1043;
    end else if (remaining <= 1248) begin
      counts = 6'b10_01_10;
      capacity = 11'd1133;
    end else if (remaining <= 1344) begin
      counts = 6'b10_10_01;
      capacity = 11'd1232;
    end else begin
      counts = 6'b10_10_10;
      capacity = 11'd1322;
    end
  end
  assign {n512, n256, n128} = counts;
  assign n64 = length == 0 || tail == 0 ? 0 : tail <= 45 ? 1 : tail <= 90 ? 2 : 3;
  assign coded_bits = {1'b0,n1024,10'b0}+{1'b0,n512,9'b0}+
                      {2'b0,n256,8'b0}+{3'b0,n128,7'b0}+{4'b0,n64,6'b0};
endmodule
