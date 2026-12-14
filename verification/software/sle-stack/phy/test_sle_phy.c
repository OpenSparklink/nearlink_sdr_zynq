/* SPDX-License-Identifier: AGPL-3.0-only */
/* Unit tests: compare the PHY C ABI against Python-reference-generated
 * vectors in test_vectors.h (see gen_test_vectors.py). */
#include "sle_phy.h"
#include "test_vectors.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_fail = 0;
#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            g_fail++;                                                                              \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fprintf(stderr, "\n");                                                                 \
        }                                                                                          \
    } while (0)

static void bits_from_str(const char *s, uint8_t *out, size_t n) {
    for (size_t i = 0; i < n; i++)
        out[i] = (uint8_t)(s[i] - '0');
}

static void hex_to_bytes(const char *hex, uint8_t *out, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned v;
        sscanf(hex + 2 * i, "%2x", &v);
        out[i] = (uint8_t)v;
    }
}

static void test_broadcast_encode(void) {
    for (int i = 0; i < SLE_TV_BROADCAST_COUNT; i++) {
        const sle_tv_broadcast_t *tv = &sle_tv_broadcast[i];
        uint8_t payload[SLE_MAX_PAYLOAD_BYTES];
        hex_to_bytes(tv->payload_hex, payload, (size_t)tv->length);

        uint8_t out_bits[SLE_MAX_FRAME_BITS];
        size_t n =
            sle_encode_broadcast(out_bits, payload, (size_t)tv->length, (uint8_t)tv->seed, 0, 0, 0);
        size_t expect_n = strlen(tv->bits);
        CHECK(n == expect_n, "encode len %zu != %zu (payload_len=%d)", n, expect_n, tv->length);

        uint8_t expect_bits[SLE_MAX_FRAME_BITS];
        bits_from_str(tv->bits, expect_bits, expect_n);
        int mismatch = -1;
        for (size_t b = 0; b < n && b < expect_n; b++)
            if (out_bits[b] != expect_bits[b]) {
                mismatch = (int)b;
                break;
            }
        CHECK(mismatch == -1, "encode bit mismatch at %d (payload_len=%d)", mismatch, tv->length);

        /* round-trip decode */
        uint8_t sync_bits[32];
        for (int k = 0; k < 32; k++)
            sync_bits[k] = (uint8_t)((SLE_BROADCAST_SYNC_WORD >> k) & 1u);
        sle_frame_t fr;
        sle_decode_status_t st =
            sle_decode_broadcast(out_bits, n, (uint8_t)tv->seed, sync_bits, &fr);
        CHECK(st == SLE_DECODE_OK, "decode status %d (payload_len=%d)", st, tv->length);
        CHECK(fr.crc12_ok && fr.crc24_ok, "crc not ok (payload_len=%d)", tv->length);
        CHECK(fr.payload_len == (uint16_t)tv->length,
              "payload_len %u != %d",
              fr.payload_len,
              tv->length);
        CHECK(memcmp(fr.payload, payload, (size_t)tv->length) == 0,
              "payload mismatch (len=%d)",
              tv->length);
    }
    printf("test_broadcast_encode: %d cases\n", SLE_TV_BROADCAST_COUNT);
}

static void test_sync_from_lid(void) {
    uint8_t bits[32];
    sle_sync_from_lid(0xFFFFFF, bits);
    uint32_t v = sle_bits_to_u32_lsb(bits, 32);
    CHECK(v == SLE_BROADCAST_SYNC_WORD,
          "sync_from_lid(0xFFFFFF)=0x%08X expected 0x%08X",
          v,
          SLE_BROADCAST_SYNC_WORD);

    uint8_t expect1[32];
    bits_from_str(sle_tv_sync_all1, expect1, 32);
    CHECK(memcmp(bits, expect1, 32) == 0, "sync_from_lid(0xFFFFFF) bit mismatch vs python");

    uint8_t bits2[32];
    sle_sync_from_lid(SLE_TV_LID_E56436, bits2);
    uint8_t expect2[32];
    bits_from_str(sle_tv_sync_e56436, expect2, 32);
    CHECK(memcmp(bits2, expect2, 32) == 0, "sync_from_lid(0xE56436) bit mismatch vs python");

    /* check_window round trip */
    uint32_t lid_out = 0;
    int ok = sle_sync_check_window(bits2, &lid_out);
    CHECK(ok && lid_out == SLE_TV_LID_E56436,
          "check_window round trip failed (ok=%d lid=0x%06X)",
          ok,
          lid_out);

    printf("test_sync_from_lid: ok\n");
}

static void test_connect_decode(void) {
    uint8_t sync_bits[32];
    sle_sync_from_lid(SLE_TV_LID_E56436, sync_bits);
    uint16_t expect_init;
    sscanf(sle_tv_conn_sync_int_hex, "0x%hx", &expect_init);
    uint16_t actual_init = (uint16_t)(sle_bits_to_u32_lsb(sync_bits, 32) & 0xFFF);
    CHECK(actual_init == expect_init,
          "crc12 init 0x%03X != python 0x%03X",
          actual_init,
          expect_init);

    for (int i = 0; i < SLE_TV_CONN_FRAME_COUNT; i++) {
        const sle_tv_conn_frame_t *tv = &sle_tv_conn_frames[i];
        uint8_t bits[64];
        memcpy(bits, sync_bits, 32);
        bits_from_str(tv->raw_header, bits + 32, 32);

        sle_frame_t fr;
        sle_decode_status_t st = sle_decode_connect(bits, 64, sync_bits, &fr);
        CHECK(st == SLE_DECODE_OK, "connect decode status %d (t=%f)", st, tv->t);
        CHECK(fr.seed == (uint8_t)tv->seed, "seed %d != %d (t=%f)", fr.seed, tv->seed, tv->t);
        CHECK(fr.conn_pkt_type == (uint8_t)tv->pkt_type, "pkt_type mismatch (t=%f)", tv->t);
        CHECK(fr.conn_empty == (uint8_t)tv->empty, "empty mismatch (t=%f)", tv->t);
        CHECK(fr.conn_sn == (uint8_t)tv->sn, "sn mismatch (t=%f)", tv->t);
        CHECK(fr.conn_nesn == (uint8_t)tv->nesn, "nesn mismatch (t=%f)", tv->t);
        CHECK(fr.conn_flow == (uint8_t)tv->flow, "flow mismatch (t=%f)", tv->t);
        CHECK(fr.conn_mgmt_rx == (uint8_t)tv->mgmt_rx, "mgmt_rx mismatch (t=%f)", tv->t);
        CHECK(fr.length == (uint16_t)tv->length, "length mismatch (t=%f)", tv->t);
    }
    printf("test_connect_decode: %d frames\n", SLE_TV_CONN_FRAME_COUNT);
}

static void test_connect_config(void) {
    static uint8_t bits[SLE_MAX_FRAME_BITS + 8];
    static uint8_t payload[SLE_MAX_CONNECT_PAYLOAD_BYTES + 1];
    sle_frame_t fr;
    for (size_t i = 0; i < sizeof payload; i++)
        payload[i] = (uint8_t)(i * 37u + 3u);
    sle_connect_config_t cfg = {0xE56436u, 92, SLE_CRC_TYPE_24, 0xAB123456u, 0};
    CHECK(sle_connect_config_validate(&cfg) == SLE_DECODE_OK, "valid config rejected");
    const size_t lengths[] = {0, 1, 255, 256, 2047};
    for (size_t k = 0; k < sizeof lengths / sizeof lengths[0]; k++) {
        size_t len = lengths[k];
        uint8_t empty = (uint8_t)(len == 0);
        size_t n = sle_encode_connect_config(bits,
                                             SLE_MAX_FRAME_BITS,
                                             payload,
                                             len,
                                             &cfg,
                                             2,
                                             empty,
                                             1,
                                             0,
                                             1,
                                             0,
                                             0);
        CHECK(n == 64 + (empty ? 0 : len * 8 + 24), "wrong encoded size len=%zu n=%zu", len, n);
        if (!n)
            continue;
        CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_OK,
              "configured decode failed len=%zu",
              len);
        CHECK(fr.length == len && fr.payload_len == len && fr.conn_empty == empty,
              "decoded header/length wrong len=%zu",
              len);
        CHECK(memcmp(fr.payload, payload, len) == 0, "decoded payload mismatch len=%zu", len);
        if (len) {
            sle_connect_config_t low_cfg = cfg;
            low_cfg.crc_init &= 0xffffffu;
            CHECK(sle_decode_connect_config(bits, n, &low_cfg, &fr) == SLE_DECODE_OK,
                  "CRC24 upper config byte changed decode len=%zu",
                  len);
            uint8_t sync[32];
            sle_sync_from_lid(cfg.lid, sync);
            CHECK(sle_decode_connect(bits, n, sync, &fr) == SLE_DECODE_NEED_CONFIG,
                  "legacy decoder accepted nonempty without CRC config len=%zu",
                  len);
            CHECK(sle_decode_connect_config(bits, n - 1, &cfg, &fr) == SLE_DECODE_NEED_MORE,
                  "truncated frame accepted len=%zu",
                  len);
            bits[64 + len * 4] ^= 1;
            CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_CRC24_FAIL,
                  "bad body accepted len=%zu",
                  len);
            bits[64 + len * 4] ^= 1;
            cfg.crc_init ^= 1;
            CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_CRC24_FAIL,
                  "wrong CRC init accepted len=%zu",
                  len);
            cfg.crc_init ^= 1;
            cfg.white_seed ^= 1;
            CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_CRC12_FAIL,
                  "wrong whitening seed accepted len=%zu",
                  len);
            cfg.white_seed ^= 1;
            if (len > 255) {
                cfg.max_payload_bytes = 255;
                CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_BAD_LENGTH,
                      "configured decode payload capacity ignored len=%zu",
                      len);
                cfg.max_payload_bytes = 0;
            }
        }
        bits[32] ^= 1;
        CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_CRC12_FAIL,
              "bad header accepted len=%zu",
              len);
        bits[32] ^= 1;
        cfg.lid ^= 1;
        CHECK(sle_decode_connect_config(bits, n, &cfg, &fr) == SLE_DECODE_SYNC_MISMATCH,
              "wrong lid accepted len=%zu",
              len);
        cfg.lid ^= 1;
    }
    CHECK(sle_encode_connect_config(bits,
                                    SLE_MAX_FRAME_BITS,
                                    payload,
                                    2048,
                                    &cfg,
                                    2,
                                    0,
                                    1,
                                    0,
                                    1,
                                    0,
                                    0)
              == 0,
          "2048-byte payload accepted");
    CHECK(sle_encode_connect_config(bits, 63, payload, 0, &cfg, 2, 1, 1, 0, 1, 0, 0) == 0,
          "short output capacity accepted");
    CHECK(sle_encode_connect_config(bits, SLE_MAX_FRAME_BITS, payload, 1, &cfg, 4, 0, 1, 0, 1, 0, 0)
              == 0,
          "out-of-range pkt_type accepted");
    CHECK(sle_encode_connect_config(bits, SLE_MAX_FRAME_BITS, payload, 1, &cfg, 2, 1, 1, 0, 1, 0, 0)
              == 0,
          "empty/length conflict accepted");
    CHECK(sle_encode_connect_config(bits, SLE_MAX_FRAME_BITS, payload, 0, &cfg, 2, 0, 1, 0, 1, 0, 0)
              == 0,
          "nonempty/zero-length conflict accepted");
    cfg.max_payload_bytes = 255;
    CHECK(
        sle_encode_connect_config(bits, SLE_MAX_FRAME_BITS, payload, 256, &cfg, 2, 0, 1, 0, 1, 0, 0)
            == 0,
        "configured payload capacity ignored");
    cfg.max_payload_bytes = 0;
    cfg.crc_type = SLE_CRC_TYPE_32;
    CHECK(sle_connect_config_validate(&cfg) == SLE_DECODE_UNSUPPORTED_CRC,
          "CRC32 not reported as unsupported");
    CHECK(sle_encode_connect_config(bits, SLE_MAX_FRAME_BITS, payload, 1, &cfg, 2, 0, 1, 0, 1, 0, 0)
              == 0,
          "CRC32 silently encoded as CRC24");
    CHECK(sle_decode_connect_config(bits, 64, &cfg, &fr) == SLE_DECODE_UNSUPPORTED_CRC,
          "CRC32 silently decoded as CRC24");
    cfg.crc_type = SLE_CRC_TYPE_24;
    cfg.white_seed = 128;
    CHECK(sle_connect_config_validate(&cfg) == SLE_DECODE_BAD_CONFIG, "out-of-range seed accepted");
    printf("test_connect_config: sizes, capacity, CRC failures, invalid config ok\n");
}

int main(void) {
    test_broadcast_encode();
    test_sync_from_lid();
    test_connect_decode();
    test_connect_config();
    if (g_fail) {
        fprintf(stderr, "%d checks FAILED\n", g_fail);
        return 1;
    }
    printf("all sle_phy unit tests passed\n");
    return 0;
}
