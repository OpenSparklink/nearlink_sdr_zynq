// SPDX-License-Identifier: AGPL-3.0-only
// GB/T 46803.1-2025 Annex E. Filter the reliability sequence to i<N,
// then inverse-rank natural u index i. Lane 0 occupies the low ten bits.
// The word address is N/8 + floor(i/8), N in {64,128,256,512,1024}.
module sle_phy_polar_rank #(
    parameter GENERAL_K = 1,
    parameter RANK_ONLY = 0
) (
    input wire clk,
    input wire [7:0] address,
    input wire [7:0] n_words,
    input wire [10:0] k,
    output wire [79:0] ranks,
    output wire [7:0] frozen
);
  function [79:0] rank_word(input [7:0] address);
    case (address)
      8'd8: rank_word = 80'h0500a0200301c0200400;
      8'd9: rank_word = 80'h0a01a0600e0540c02404;
      8'd10: rank_word = 80'h0a82006c1005c0d02c05;
      8'd11: rank_word = 80'h0e4300b8230b01d07c12;
      8'd12: rank_word = 80'h0b421078130701103c06;
      8'd13: rank_word = 80'h0e8330c4260bc2408816;
      8'd14: rank_word = 80'h0ec350d0290c82709419;
      8'd15: rank_word = 80'h0fc3e0f4380f0370d82b;
      8'd16: rank_word = 80'h0580b0200301c0200400;
      8'd17: rank_word = 80'h0d41e0700f0600d02804;
      8'd18: rank_word = 80'h0dc260801206c0e03005;
      8'd19: rank_word = 80'h164430fc2b0ec2209414;
      8'd20: rank_word = 80'h0f427090150841304006;
      8'd21: rank_word = 80'h17848114311002d0a819;
      8'd22: rank_word = 80'h1804d12c3611c330b81d;
      8'd23: rank_word = 80'h1dc6b1a0561905313c3a;
      8'd24: rank_word = 80'h110300b01a0a41704409;
      8'd25: rank_word = 80'h18851130381242f0d01f;
      8'd26: rank_word = 80'h198551483e138390c823;
      8'd27: rank_word = 80'h1e46f1b45d1a45a15c42;
      8'd28: rank_word = 80'h1b05b16046150410f028;
      8'd29: rank_word = 80'h1e8721c0631b85f1704a;
      8'd30: rank_word = 80'h1ec741cc671c46518450;
      8'd31: rank_word = 80'h1fc7e1f4781f0761d46a;
      8'd32: rank_word = 80'h05c0b0200301c0200400;
      8'd33: rank_word = 80'h0f82107c100680d02804;
      8'd34: rank_word = 80'h1042a08c130780e03005;
      8'd35: rank_word = 80'h1e0521343111c260a415;
      8'd36: rank_word = 80'h1242c0a0160941404406;
      8'd37: rank_word = 80'h2005a15839138330bc1b;
      8'd38: rank_word = 80'h21863178401603c0d020;
      8'd39: rank_word = 80'h3049d258702386b19446;
      8'd40: rank_word = 80'h150380c81c0b81904809;
      8'd41: rank_word = 80'h224681844316c350f422;
      8'd42: rank_word = 80'h2486f1a84a190450ec27;
      8'd43: rank_word = 80'h32ca72847f2607a1c450;
      8'd44: rank_word = 80'h27c7c1d0571b84f1202d;
      8'd45: rank_word = 80'h33cb12ac8a28c851f45c;
      8'd46: rank_word = 80'h354b82c8942b49021c66;
      8'd47: rank_word = 80'h3cce3378c4368bf2e89b;
      8'd48: rank_word = 80'h19c420fc240e81d0600f;
      8'd49: rank_word = 80'h278771cc511b44b1102b;
      8'd50: rank_word = 80'h294821ec591d45313030;
      8'd51: rank_word = 80'h350b72c0912a48820c60;
      8'd52: rank_word = 80'h2b88c210621f85d15436;
      8'd53: rank_word = 80'h364be2e49a2d09523c6c;
      8'd54: rank_word = 80'h370c6308a42f0a025c76;
      8'd55: rank_word = 80'h3d0eb398d1384cd320ac;
      8'd56: rank_word = 80'h2ec9924c722346917c37;
      8'd57: rank_word = 80'h380ca314a8300a227079;
      8'd58: rank_word = 80'h39cd0330b331caa29881;
      8'd59: rank_word = 80'h3e4ee3b0db3a0d6348b6;
      8'd60: rank_word = 80'h3a4d734cbd338b52bc8b;
      8'd61: rank_word = 80'h3e8f13bce23b4dd360c3;
      8'd62: rank_word = 80'h3f0f53c8e53c0e437cc9;
      8'd63: rank_word = 80'h3fcfe3f4f83ecf73d8ea;
      8'd64: rank_word = 80'h0600b0200301c0200400;
      8'd65: rank_word = 80'h114220801006c0d02804;
      8'd66: rank_word = 80'h1242d0941307c0e03005;
      8'd67: rank_word = 80'h2385d16036140290b016;
      8'd68: rank_word = 80'h148310ac1709c1504406;
      8'd69: rank_word = 80'h26c6718c40164380d01c;
      8'd70: rank_word = 80'h294741b448194430e421;
      8'd71: rank_word = 80'h428c72ec832c87e1d84f;
      8'd72: rank_word = 80'h17c3f0dc1d0cc1a04809;
      8'd73: rank_word = 80'h2a4791c04c1a03a11023;
      8'd74: rank_word = 80'h2dc821f0541d44e1082a;
      8'd75: rank_word = 80'h478d73349a304902145b;
      8'd76: rank_word = 80'h32895224642045a14432;
      8'd77: rank_word = 80'h4b0ea384ab348a42586b;
      8'd78: rank_word = 80'h4e4f83acb938cb429c77;
      8'd79: rank_word = 80'h65d5b53911511063f0c4;
      8'd80: rank_word = 80'h1e04a11c261041e0640f;
      8'd81: rank_word = 80'h3248c2205c200551342e;
      8'd82: rank_word = 80'h350a1250662285e15835;
      8'd83: rank_word = 80'h4d4f63a0b6374a82886f;
      8'd84: rank_word = 80'h390ad28c712646c1883c;
      8'd85: rank_word = 80'h50d033ecc33b4ba2cc7f;
      8'd86: rank_word = 80'h53113434d33f8cb2f88b;
      8'd87: rank_word = 80'h661745913056526464e2;
      8'd88: rank_word = 80'h3f4c22e0872b87b1b83e;
      8'd89: rank_word = 80'h5591d448d8424ce3148f;
      8'd90: rank_word = 80'h5992e494ec45cde3549f;
      8'd91: rank_word = 80'h6c9835e5465b53b4c8f2;
      8'd92: rank_word = 80'h5c53d4d0ff4a0ef394ac;
      8'd93: rank_word = 80'h6ed8e6195a5f94d50910;
      8'd94: rank_word = 80'h7299c651636255c5451c;
      8'd95: rank_word = 80'h7add5731ad715a667d72;
      8'd96: rank_word = 80'h24c6015c2f14c2809014;
      8'd97: rank_word = 80'h3d0af2a8722706918430;
      8'd98: rank_word = 80'h3d4bd2d47d2c0731a83b;
      8'd99: rank_word = 80'h52d1443cd6414c82f084;
      8'd100: rank_word = 80'h438cc2fc912c4861e83d;
      8'd101: rank_word = 80'h5892a48ce0454d934498;
      8'd102: rank_word = 80'h5b9374bcf1488e737c97;
      8'd103: rank_word = 80'h6dd8b609505e1474fd01;
      8'd104: rank_word = 80'h47ce63709e33c9223446;
      8'd105: rank_word = 80'h5d9414e0f94b4ee3a4a6;
      8'd106: rank_word = 80'h6014f5150b4e9003dcc6;
      8'd107: rank_word = 80'h7099d64d676215e5491b;
      8'd108: rank_word = 80'h63d605612152916420db;
      8'd109: rank_word = 80'h72daa685756596b5952b;
      8'd110: rank_word = 80'h735a36b98169d7a5cd3c;
      8'd111: rank_word = 80'h7bde2779bf759bc6d58c;
      8'd112: rank_word = 80'h4f9023e8c03c0a02744b;
      8'd113: rank_word = 80'h6455d5511a5250c410d0;
      8'd114: rank_word = 80'h665695852755520460da;
      8'd115: rank_word = 80'h745b16a57f681705b133;
      8'd116: rank_word = 80'h6917b5bd365a129490f3;
      8'd117: rank_word = 80'h75db96b18d6c1845f148;
      8'd118: rank_word = 80'h76dc46f99a6d99261d57;
      8'd119: rank_word = 80'h7d5e7791ce785c7721a2;
      8'd120: rank_word = 80'h6d18a615535f5404c507;
      8'd121: rank_word = 80'h775c67019e6f5956415f;
      8'd122: rank_word = 80'h795cf725ab70da566d6a;
      8'd123: rank_word = 80'h7e1ee7b1da7a1d474db3;
      8'd124: rank_word = 80'h7a5d9749b8741af6a177;
      8'd125: rank_word = 80'h7e9f37c1e07b5dc761ba;
      8'd126: rank_word = 80'h7edf27d1e67c5e377dc1;
      8'd127: rank_word = 80'h7fdfe7f5f97f1f77d9ea;
      8'd128: rank_word = 80'h0600b0200301c0200400;
      8'd129: rank_word = 80'h13023084100700d02804;
      8'd130: rank_word = 80'h1402f098130800e03005;
      8'd131: rank_word = 80'h2806517c3915c2a0b816;
      8'd132: rank_word = 80'h164330b4170a01504406;
      8'd133: rank_word = 80'h2bc711b0471803b0dc1d;
      8'd134: rank_word = 80'h2e8811e04f1bc4a0f422;
      8'd135: rank_word = 80'h51cec368923408d20c56;
      8'd136: rank_word = 80'h19c460e81e0d81a04809;
      8'd137: rank_word = 80'h304871ec531c83e12c24;
      8'd138: rank_word = 80'h358912285b208551242c;
      8'd139: rank_word = 80'h595003c8ae390a225063;
      8'd140: rank_word = 80'h3bca92686d2406116035;
      8'd141: rank_word = 80'h5f91a434c33e8b92a876;
      8'd142: rank_word = 80'h64d2d46cd8444d32fc85;
      8'd143: rank_word = 80'h919cc6c95168d424cce9;
      8'd144: rank_word = 80'h21851138271201f0640f;
      8'd145: rank_word = 80'h3b89d2646423c5c15030;
      8'd146: rank_word = 80'h3f0b62a07026c6617438;
      8'd147: rank_word = 80'h62d2945cd5420c02dc7a;
      8'd148: rank_word = 80'h448c62e07c2b4771a840;
      8'd149: rank_word = 80'h6893d4c8e8474d93448e;
      8'd150: rank_word = 80'h6c153534fb4dcf03849c;
      8'd151: rank_word = 80'h91dff76182715725710e;
      8'd152: rank_word = 80'h4d4e735c98324891e444;
      8'd153: rank_word = 80'h6fd6454901518f43a8a1;
      8'd154: rank_word = 80'h779805b91c569093f4b4;
      8'd155: rank_word = 80'ha0614819a87b99661125;
      8'd156: rank_word = 80'h7e999629385d52044cc5;
      8'd157: rank_word = 80'ha7e3785dc6839b167d50;
      8'd158: rank_word = 80'hade4f905d68a1cd6e163;
      8'd159: rank_word = 80'hcfae7b2a75aca65959fd;
      8'd160: rank_word = 80'h29c68178311682909414;
      8'd161: rank_word = 80'h49cca3087e2c0731a432;
      8'd162: rank_word = 80'h4a0df3508b3347f1d03f;
      8'd163: rank_word = 80'h6bd5653cfe504ed37893;
      8'd164: rank_word = 80'h538f1388a433c9522042;
      8'd165: rank_word = 80'h751795b10c561023e0ac;
      8'd166: rank_word = 80'h7bd8d605245ad15428ab;
      8'd167: rank_word = 80'ha5e2b84db7815a966d3a;
      8'd168: rank_word = 80'h59914418b33d8a527c4d;
      8'd169: rank_word = 80'h80d9e6492e5fd1f464bb;
      8'd170: rank_word = 80'h841b669948655394a8eb;
      8'd171: rank_word = 80'haba51901e1899d06ed5e;
      8'd172: rank_word = 80'h8e1d27116a6b95951105;
      8'd173: rank_word = 80'hb0e6b97600915e776d7c;
      8'd174: rank_word = 80'hb46619da1199a077f997;
      8'd175: rank_word = 80'hd3b1ac2ea5bb6a0a5230;
      8'd176: rank_word = 80'h6693c4c4e348cb52c452;
      8'd177: rank_word = 80'h8e9cf6f55d6ad49500f7;
      8'd178: rank_word = 80'h925e374d746f96956d03;
      8'd179: rank_word = 80'hb56809a60f965f97a585;
      8'd180: rank_word = 80'h98a097d18c789785b526;
      8'd181: rank_word = 80'hbbe9b9ce319fa15829aa;
      8'd182: rank_word = 80'hc0ab0a924aa563e889c3;
      8'd183: rank_word = 80'hdb72dc86d2c5ab4ad65e;
      8'd184: rank_word = 80'ha1e2a859bc82d9c60d43;
      8'd185: rank_word = 80'hc26b3a9e55a86428e5d1;
      8'd186: rank_word = 80'hc8ad3ada6cabe63935e4;
      8'd187: rank_word = 80'he274cd0af8cc2e4b6686;
      8'd188: rank_word = 80'hcd6f4b5a9ab527c99e04;
      8'd189: rank_word = 80'he7366d5712d2304bc69e;
      8'd190: rank_word = 80'he8b61da728d6f1ec32a8;
      8'd191: rank_word = 80'hf63c3eeb8decb7ddd73c;
      8'd192: rank_word = 80'h31c801d43c188340ac1b;
      8'd193: rank_word = 80'h528e0370973308c21041;
      8'd194: rank_word = 80'h5890f41ca636c9e25843;
      8'd195: rank_word = 80'h8359d639305f522440bc;
      8'd196: rank_word = 80'h6212b484be42cb228c45;
      8'd197: rank_word = 80'h861c16cd4c6813e4d0c8;
      8'd198: rank_word = 80'h8d1d9739676e955514d2;
      8'd199: rank_word = 80'hba668961ed931ea7556f;
      8'd200: rank_word = 80'h6b54b4fcce4bcc42f46b;
      8'd201: rank_word = 80'h8f1e8775717255f55ce5;
      8'd202: rank_word = 80'h949f17b18775d77584f5;
      8'd203: rank_word = 80'hbc2909de219a9f87c994;
      8'd204: rank_word = 80'h9c20c821a57dd9061904;
      8'd205: rank_word = 80'hc16a2a6244a162d881b5;
      8'd206: rank_word = 80'hc4ec5ab65fa8e4b8d9c8;
      8'd207: rank_word = 80'he1f44ccee5c8edab227b;
      8'd208: rank_word = 80'h78173580f3550dd32c6e;
      8'd209: rank_word = 80'h9b6017f1987cd895e8ff;
      8'd210: rank_word = 80'ha0a29875b4809a464518;
      8'd211: rank_word = 80'hc1abcaa653a76438c9c7;
      8'd212: rank_word = 80'haaa3d8fdda8b1c06b12c;
      8'd213: rank_word = 80'hc96ceb1a71ae257939e5;
      8'd214: rank_word = 80'hcdae6b7e83b2e79981fb;
      8'd215: rank_word = 80'he7767d5f15d26fcbba93;
      8'd216: rank_word = 80'hb2672971f0941dc72d3b;
      8'd217: rank_word = 80'hd06f6ba28db8a8a9ea1b;
      8'd218: rank_word = 80'hd530fbeeabbce92a2e23;
      8'd219: rank_word = 80'he9778dbb2cd731dc52c0;
      8'd220: rank_word = 80'hd8f20c5ecfc1ebaac633;
      8'd221: rank_word = 80'hed78bdfb45dd337caadb;
      8'd222: rank_word = 80'hf0794e3f59e074ace6fe;
      8'd223: rank_word = 80'hfafd7f3bacf1ba1e6764;
      8'd224: rank_word = 80'h849a163d165ecf93987d;
      8'd225: rank_word = 80'haf6488bdca87db969d1e;
      8'd226: rank_word = 80'hb0a5496deb8eddf70936;
      8'd227: rank_word = 80'hcf6ebb8288b6274991f5;
      8'd228: rank_word = 80'hb8e7d9be1a969f679968;
      8'd229: rank_word = 80'hd4301bde99bb28fa261e;
      8'd230: rank_word = 80'hd771bc3abfc02a6a5a24;
      8'd231: rank_word = 80'hec384de738dbf2bc9ecc;
      8'd232: rank_word = 80'hbea9ca3225a121c86570;
      8'd233: rank_word = 80'hdaf29c62c7c2ab9ab235;
      8'd234: rank_word = 80'hddb3acc6dcc72d0afa78;
      8'd235: rank_word = 80'hf0393e3b5ae0b4bceef9;
      8'd236: rank_word = 80'he1b52d1effccaf2b7a8e;
      8'd237: rank_word = 80'hf27a4e6b6ae4b5fd5b11;
      8'd238: rank_word = 80'hf43afe9f7ce8371d971f;
      8'd239: rank_word = 80'hfcfdff77bef57b9ecf88;
      8'd240: rank_word = 80'hc9acdb126eaee2e89d76;
      8'd241: rank_word = 80'he174fd02f5cd2e1b5e7f;
      8'd242: rank_word = 80'he4760d4f08d0efdbaa91;
      8'd243: rank_word = 80'hf33abe8f77e5f5eda319;
      8'd244: rank_word = 80'he7b70d8b24d630dc0ec1;
      8'd245: rank_word = 80'hf53b6eb783ea37bdcb2f;
      8'd246: rank_word = 80'hf6fbfeef95ec78adff46;
      8'd247: rank_word = 80'hfc3e6f93cff87c8f179b;
      8'd248: rank_word = 80'hebb80deb3fdcf2ec42dd;
      8'd249: rank_word = 80'hf7bc7ef398ee390e334d;
      8'd250: rank_word = 80'hf97cbf2baaf139fe5b51;
      8'd251: rank_word = 80'hfe3eefb3d9f9fd3f47b4;
      8'd252: rank_word = 80'hfa7d6f4bb7f37a9e9b6c;
      8'd253: rank_word = 80'hfebf4fbfe2fb7dcf6bbd;
      8'd254: rank_word = 80'hfeff5fcbe8fc7e3f83c2;
      8'd255: rank_word = 80'hffffeff7f9ff3f7fdbea;
      default: rank_word = 80'h0;
    endcase
  endfunction

  function [7:0] frozen_word(input [7:0] address, input [10:0] limit);
    reg [79:0] ranks;
    integer lane;
    begin
      ranks = rank_word(address);
      for (lane = 0; lane < 8; lane = lane + 1)
      frozen_word[lane] = {1'b0, ranks[lane*10+:10]} < limit;
    end
  endfunction

  if (GENERAL_K || RANK_ONLY) begin : rank_lookup
    reg [79:0] ranks_q;
    always @(posedge clk) ranks_q <= rank_word(address);
    assign ranks = ranks_q;
  end else assign ranks = 0;

  if (!RANK_ONLY) begin : mask_lookup
    // N64 rows for K=1..45 and K=48, followed by the full larger blocks
    // used by the 1..255-byte FT2 layout. Each word supplies eight u bits.
    (* rom_style = "block" *) reg [7:0] masks[0:607];
    integer row, word_index;
    initial begin
      for (row = 0; row < 46; row = row + 1) begin
        for (word_index = 0; word_index < 8; word_index = word_index + 1) begin
          masks[8*row+word_index] = frozen_word(8 + word_index, 64 - (row == 45 ? 48 : row + 1));
        end
      end
      for (word_index = 16; word_index < 256; word_index = word_index + 1) begin
        masks[352+word_index] = frozen_word(
            word_index, word_index < 32 ? 38 : word_index < 64 ? 67 : word_index < 128 ? 130 : 256);
      end
    end

    wire [5:0] short_row = k == 48 ? 6'd45 : k[5:0] - 1'b1;
    wire [9:0] mask_address = n_words == 8 ? {1'b0, short_row, address[2:0]} :
                                            10'd352 + {2'b0, address};
    reg [7:0] mask_q;
    always @(posedge clk) mask_q <= masks[mask_address];

    if (GENERAL_K) begin : general_profile
      reg use_mask_q;
      reg [10:0] limit_q;
      always @(posedge clk) begin
        use_mask_q <= (n_words == 8 && ((k >= 1 && k <= 45) || k == 48)) ||
                      (n_words == 16 && k == 90) || (n_words == 32 && k == 189) ||
                      (n_words == 64 && k == 382) || (n_words == 128 && k == 768);
        limit_q <= {n_words, 3'b000} - k;
      end
      genvar lane;
      for (lane = 0; lane < 8; lane = lane + 1) begin : compare_rank
        assign frozen[lane] = use_mask_q ? mask_q[lane] : {1'b0, ranks[lane*10+:10]} < limit_q;
      end
    end else assign frozen = mask_q;
  end else assign frozen = 0;
endmodule
