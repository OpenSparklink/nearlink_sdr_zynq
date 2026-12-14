// SPDX-License-Identifier: AGPL-3.0-only
module tb_sec_ecdh;
  timeunit 1ns; timeprecision 1ps;

  localparam int ECDH_LIMIT = 2_500_000;
  localparam int DRBG_LIMIT = 3_000;
  localparam logic [255:0] ORDER =
      256'hffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551;
  localparam int RESEED = 0, GEN_128 = 1, GEN_256 = 2, GEN_PRIVATE = 3;
  bit clk = 0;
  always #6 clk = ~clk;

  logic reset_n = 0;
  logic e_start = 0, e_keygen = 0, e_scrub = 0;
  logic [255:0] priv = 0, peer_x = 0, peer_y = 0;
  wire e_busy, e_done, e_scrub_done, invalid_priv, invalid_point;
  wire [255:0] pub_x, pub_y, shared_x;
  sle_sec_ecdh_p256 ecdh (
      .clk(clk),
      .reset_n(reset_n),
      .start(e_start),
      .keygen(e_keygen),
      .priv(priv),
      .peer_x(peer_x),
      .peer_y(peer_y),
      .busy(e_busy),
      .done(e_done),
      .err_invalid_priv(invalid_priv),
      .err_invalid_point(invalid_point),
      .pub_x(pub_x),
      .pub_y(pub_y),
      .shared_x(shared_x),
      .scrub_req(e_scrub),
      .scrub_done(e_scrub_done)
  );

  logic d_reseed = 0, d_generate = 0, d_256 = 0, d_private = 0, d_scrub = 0;
  logic entropy_valid = 0;
  logic [255:0] entropy = 0;
  wire d_busy, d_done, d_valid, d_scrub_done, entropy_ready, unseeded, reseed_required;
  wire aes_req, aes_ready, block_valid;
  wire [127:0] aes_key, aes_block, aes_result;
  wire aes_grant = aes_req && aes_ready;
  wire [255:0] drbg_result;
  sle_sec_drbg drbg (
      .clk(clk),
      .reset_n(reset_n),
      .reseed(d_reseed),
      .generate_req(d_generate),
      .generate_256(d_256),
      .generate_private(d_private),
      .entropy_valid(entropy_valid),
      .entropy_ready(entropy_ready),
      .entropy_word(entropy),
      .busy(d_busy),
      .done(d_done),
      .result_valid(d_valid),
      .result(drbg_result),
      .err_unseeded(unseeded),
      .err_reseed_required(reseed_required),
      .aes_req(aes_req),
      .aes_grant(aes_grant),
      .aes_key(aes_key),
      .aes_block(aes_block),
      .aes_result(aes_result),
      .aes_result_valid(block_valid),
      .scrub_req(d_scrub),
      .scrub_done(d_scrub_done)
  );
  sle_sec_aes8 aes (
      .clk(clk),
      .reset_n(reset_n),
      .next(aes_grant),
      .ready(aes_ready),
      .key(aes_key),
      .block(aes_block),
      .result(aes_result),
      .result_valid(block_valid)
  );

  int aes_grants = 0;
  always @(posedge clk) begin
    if (aes_grant) aes_grants <= aes_grants + 1;
  end

  task automatic check_ecdh_workspace;
    if ({ecdh.scalar, ecdh.peer, ecdh.swap_a, ecdh.swap_b,
         ecdh.scalar_nonzero, ecdh.scalar_less, ecdh.point_nonzero, ecdh.coord_less,
         ecdh.x_less, ecdh.keygen_op, ecdh.doubling, ecdh.after_step, ecdh.bit_index,
         ecdh.exponent_index, ecdh.invalid_priv, ecdh.invalid_point, ecdh.completing,
         ecdh.read_a, ecdh.read_b} !== '0)
      $fatal(1, "ECDH workspace register residue");
    if ({ecdh.field.b_word, ecdh.field.q_word, ecdh.field.q_product, ecdh.field.base_zero,
         ecdh.field.q_times_max_lo, ecdh.field.q_times_max_hi, ecdh.field.mont_carry,
         ecdh.field.accumulator_top, ecdh.field.add_carry, ecdh.field.use_reduced,
         ecdh.field.ab_ll, ecdh.field.ab_lh, ecdh.field.ab_hl, ecdh.field.ab_hh,
         ecdh.field.ab_outer, ecdh.field.ab_cross, ecdh.field.ab_product,
         ecdh.field.qp_product, ecdh.field.partial_t, ecdh.field.cross_t,
         ecdh.field.product_t, ecdh.field.sum_low, ecdh.field.sum_high,
         ecdh.field.read_valid, ecdh.field.partial_valid, ecdh.field.cross_valid,
         ecdh.field.product_valid, ecdh.field.sum_valid, ecdh.field.zero} !== '0)
      $fatal(1, "P-256 field register residue");
    for (int i = 0; i < 256; i++)
      if (ecdh.words[i] !== '0) $fatal(1, "ECDH operand RAM residue at %0d", i);
    for (int i = 0; i < 8; i++)
      if ({ecdh.field.accumulator[i], ecdh.field.reduced[i]} !== '0)
        $fatal(1, "P-256 scratch RAM residue at %0d", i);
  endtask

  task automatic ecdh_scrub;
    int cycles = 0;
    e_scrub = 1;
    while (!e_scrub_done && cycles < 260) begin
      @(negedge clk);
      cycles++;
      if (e_done) $fatal(1, "ECDH completed during scrub");
    end
    if (!e_scrub_done || !e_busy) $fatal(1, "ECDH scrub handshake failed");
    check_ecdh_workspace();
    if ({pub_x, pub_y, shared_x, invalid_priv, invalid_point} !== '0)
      $fatal(1, "ECDH outputs retained across scrub");
    @(negedge clk);
    if (e_scrub_done || !e_busy) $fatal(1, "ECDH scrub done was not a single pulse");
    e_scrub = 0;
    @(negedge clk);
    if (e_busy) $fatal(1, "ECDH busy after scrub release");
  endtask

  task automatic run_ecdh;
    int vectors, parsed, cycles;
    logic [1:0] errors;
    logic [255:0] x, y, secret;
    string name;
    bit ladder_started;
    vectors = $fopen("ecdh_vectors.txt", "r");
    if (!vectors) $fatal(1, "Cannot read ECDH vectors");
    while (!$feof(
        vectors
    )) begin
      parsed = $fscanf(
          vectors,
          "%s %h %h %h %h %h %h %h %h",
          name,
          e_keygen,
          priv,
          peer_x,
          peer_y,
          x,
          y,
          secret,
          errors
      );
      if (parsed <= 0 && $feof(vectors)) break;
      if (parsed != 9) $fatal(1, "Malformed ECDH vector");
      if (e_busy) $fatal(1, "%s: ECDH busy at start", name);
      e_start = 1;
      @(negedge clk);
      e_start = 0;
      cycles = 1;
      ladder_started = 0;
      while (!e_done && cycles < ECDH_LIMIT) begin
        if (ecdh.state == ecdh.SWAP_READ) ladder_started = 1;
        @(negedge clk);
        cycles++;
      end
      if (!e_done || e_busy) $fatal(1, "%s: ECDH timed out at %0d cycles", name, cycles);
      if ({invalid_point, invalid_priv} !== errors || ladder_started != (errors == 0))
        $fatal(1, "%s: ECDH rejection or ladder entry mismatch", name);
      if ({pub_x, pub_y, shared_x} !== {x, y, secret}) $fatal(1, "%s: ECDH output mismatch", name);
      check_ecdh_workspace();
      $display("PASS ECDH %s (%0d cycles)", name, cycles);
      if (name == "b_times_a") begin
        if (shared_x == 0) $fatal(1, "ECDH scrub setup needs a retained DHKey");
        ecdh_scrub();
        $display("PASS ECDH retained output scrub");
      end
    end
    $fclose(vectors);

    priv = ORDER - 1;
    e_keygen = 1;
    e_start = 1;
    @(negedge clk);
    e_start = 0;
    // Interrupt the first Montgomery product while the multiplier holds data.
    cycles  = 0;
    while (ecdh.field.ab_ll == 0 && cycles < 1000) begin
      @(negedge clk);
      cycles++;
    end
    if (cycles == 1000 || ecdh.scalar == 0 || ecdh.words[64] == 0)
      $fatal(1, "ECDH scrub setup did not reach a live multiplication");
    ecdh_scrub();
    $display("PASS ECDH in-flight scrub");
  endtask

  task automatic check_drbg_scrub(input bit active);
    int cycles = 0;
    logic [255:0] pending_aes;
    if (!drbg.seeded || drbg.key == 0) $fatal(1, "DRBG scrub setup requires a live seed");
    pending_aes = {aes_key, aes_block};
    if (active && (aes_ready || pending_aes == 0))
      $fatal(1, "DRBG scrub setup requires a pending AES block");
    d_scrub = 1;
    while (!d_scrub_done && cycles < DRBG_LIMIT) begin
      @(negedge clk);
      cycles++;
      if (d_done || d_valid || aes_req) $fatal(1, "DRBG output or AES request during scrub");
      if (!aes_ready && ({aes_key, aes_block} !== pending_aes || d_scrub_done))
        $fatal(1, "DRBG interrupted AES before the granted block drained");
    end
    if (!d_scrub_done || !d_busy) $fatal(1, "DRBG scrub handshake failed");
    if ({drbg.key, drbg.counter, drbg.next_key, drbg.seed, drbg.candidate,
         drbg.reseed_counter, drbg.seeded, drbg.seeding, drbg.private_key,
         drbg.two_blocks, drbg.phase, drbg.private_limb, drbg.candidate_less,
         drbg.increment_carry, aes_key, aes_block, drbg_result, unseeded,
         reseed_required} !== '0)
      $fatal(1, "DRBG register residue");
    @(negedge clk);
    if (d_scrub_done || !d_busy) $fatal(1, "DRBG scrub done was not a single pulse");
    d_scrub = 0;
    @(negedge clk);
    if (d_busy) $fatal(1, "DRBG busy after scrub release");
    $display("PASS DRBG scrub (in-flight AES=%0d, %0d cycles)", active, cycles);
  endtask

  task automatic check_unseeded;
    int previous_grants = aes_grants;
    d_generate = 1;
    @(negedge clk);
    d_generate = 0;
    if (!d_done || d_valid || !unseeded || reseed_required || d_busy ||
        drbg_result !== '0 || aes_req || aes_grants != previous_grants)
      $fatal(1, "DRBG accepted an unseeded request");
    @(negedge clk);
    $display("PASS DRBG unseeded rejection");
  endtask

  task automatic run_drbg;
    int vectors, parsed, op, attempts, cycles, previous_grants, expected_grants;
    logic [255:0] expected;
    logic [127:0] expected_key, expected_counter;
    string name;
    check_unseeded();
    vectors = $fopen("drbg_vectors.txt", "r");
    if (!vectors) $fatal(1, "Cannot read DRBG vectors");
    while (!$feof(
        vectors
    )) begin
      parsed = $fscanf(
          vectors,
          "%s %d %h %h %h %h %d",
          name,
          op,
          entropy,
          expected,
          expected_key,
          expected_counter,
          attempts
      );
      if (parsed <= 0 && $feof(vectors)) break;
      if (parsed != 7) $fatal(1, "Malformed DRBG vector");
      if (d_busy) $fatal(1, "%s: DRBG busy at start", name);
      previous_grants = aes_grants;
      d_reseed = op == RESEED;
      d_generate = op != RESEED;
      d_256 = op == GEN_256;
      d_private = op == GEN_PRIVATE;
      @(negedge clk);
      d_reseed   = 0;
      d_generate = 0;
      if (op == RESEED) begin
        if (!entropy_ready) $fatal(1, "%s: DRBG did not request entropy", name);
        entropy_valid = 1;
        @(negedge clk);
        entropy_valid = 0;
      end
      cycles = 0;
      while (!d_done && cycles < DRBG_LIMIT) begin
        @(negedge clk);
        cycles++;
      end
      if (!d_done || d_busy || unseeded || reseed_required || d_valid !== (op != RESEED))
        $fatal(1, "%s: DRBG completion mismatch", name);
      if (drbg_result !== expected || {drbg.key, drbg.counter} !== {expected_key, expected_counter})
        $fatal(1, "%s: DRBG output or updated state mismatch", name);
      if (op == GEN_PRIVATE && !(drbg_result > 0 && drbg_result < ORDER))
        $fatal(1, "%s: generated scalar out of range", name);
      expected_grants = op == RESEED ? 2 : attempts * (op == GEN_128 ? 3 : 4);
      if (aes_grants - previous_grants != expected_grants)
        $fatal(1, "%s: DRBG accepted the wrong number of AES blocks", name);
      $display("PASS DRBG %s (%0d AES blocks)", name, expected_grants);
      @(negedge clk);
    end
    $fclose(vectors);

    d_generate = 1;
    d_256 = 1;
    d_private = 0;
    @(negedge clk);
    d_generate = 0;
    cycles = 0;
    while (aes_ready && cycles < 8) begin
      @(negedge clk);
      cycles++;
    end
    check_drbg_scrub(1);
    check_unseeded();

    d_reseed = 1;
    @(negedge clk);
    d_reseed = 0;
    if (!entropy_ready) $fatal(1, "DRBG did not request entropy after scrub");
    entropy_valid = 1;
    @(negedge clk);
    entropy_valid = 0;
    cycles = 0;
    while (!d_done && cycles < DRBG_LIMIT) begin
      @(negedge clk);
      cycles++;
    end
    if (!d_done || d_valid || reseed_required || unseeded)
      $fatal(1, "DRBG failed to re-instantiate after scrub");
    check_drbg_scrub(0);
  endtask

  initial begin
    repeat (200) @(negedge clk);
    reset_n = 1;
    repeat (260) @(negedge clk);
    if (e_busy) $fatal(1, "ECDH reset zeroization timed out");
    check_ecdh_workspace();
    run_drbg();
    run_ecdh();
    $display("PASS P-256 ECDH and AES-128 CTR_DRBG");
    $finish;
  end
endmodule
