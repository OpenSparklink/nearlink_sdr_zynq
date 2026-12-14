/* SPDX-License-Identifier: AGPL-3.0-only */
/* Offline tests; no RF or real-peer qualification.
 * From the project root:
 *   make -f build-support/software/sle-stack/Makefile build/software/sle-stack/host/test_sle_pair
 *   ./build/software/sle-stack/host/test_sle_pair
 * ARM builds use the same target under armv7/ and the configured toolchain.
 */
#include "sle_pair.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
/* Synthetic session material independently derived by gen_pair_vectors.py. */
static const char v_dh[] = "f69aa72c62086944908043484dbc29eef0c6ba3ba5d44aca983c19581f26fccc";
static const char v_lk[] = "039c597a1cf22920d5c4492ac668e194";
static const char v_sk[] = "ebce21ca914c52d6c36f8754dbd34636";
static const char v_sk_ecb[] = "d152334ccf625d6d025b1b89b63206c7";
static const char v_iv[] = "2acd2c7f70717273";

static unsigned checks;
#define CHECK(x)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(x)) {                                                                                \
            fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x);                                \
            exit(1);                                                                               \
        }                                                                                          \
    } while (0)

static const uint8_t ga[6] = {0xee, 0xef, 0x33, 0x9b, 0x8d, 0x5c};
static const uint8_t ta[6] = {1, 2, 3, 4, 5, 6};
/* Only the crypto primitives need blinding. Handoff must never draw randomness. */
static int reject_rng(void *ctx, unsigned char *b, size_t n) {
    (void)ctx;
    (void)b;
    (void)n;
    return -1;
}
static sle_pair_config_t config(void) {
    sle_pair_config_t c = {0};
    memcpy(c.g_addr, ga, 6);
    memcpy(c.t_addr, ta, 6);
    c.sync_low32 = 0x1c4eac4a;
    c.rng = reject_rng;
    c.variant = 0; /* explicit historical CMAC/zero-counter oracle */
    return c;
}
static void is_hex(const uint8_t *b, size_t n, const char *s) {
    static const char digits[] = "0123456789abcdef";
    CHECK(strlen(s) == n * 2);
    for (size_t i = 0; i < n; ++i) {
        CHECK(digits[b[i] >> 4] == s[2 * i] && digits[b[i] & 15] == s[2 * i + 1]);
    }
}

/* Use the exported crypto primitives with synthetic inputs. The C pairing
 * ABI begins at handoff, so derive its inputs here and compare each step
 * independently. pair_vectors.rs also exercises the production state machine. */
static void reverse(uint8_t *out, const uint8_t *in, size_t n) {
    for (size_t i = 0; i < n; ++i)
        out[i] = in[n - 1 - i];
}

static void derive_material(sle_pair_t *p) {
    uint8_t g[32], t[32], x[32], y[32], shared[32], dh[32];
    memset(g, 0x11, sizeof g);
    memset(t, 0x22, sizeof t);
    CHECK(!sle_p256_public_key(t, x, y));
    CHECK(!sle_p256_ecdh(g, x, y, shared));
    reverse(dh, shared, sizeof dh);
    is_hex(dh, sizeof dh, v_dh);

    /* The link MAC covers "kl", two random values and both addresses. */
    uint8_t message[46] = {'k', 'l'}, reversed[46], key[16], tag[16], lk[16];
    for (unsigned i = 0; i < 16; ++i) {
        message[2 + i] = 0x20 + i;
        message[18 + i] = 0x40 + i;
    }
    memcpy(message + 34, p->cfg.g_addr, 6);
    memcpy(message + 40, p->cfg.t_addr, 6);
    reverse(key, dh, sizeof key);
    reverse(reversed, message, sizeof message);
    CHECK(!sle_aes_cmac(key, reversed, sizeof reversed, tag));
    reverse(lk, tag, sizeof lk);
    is_hex(lk, sizeof lk, v_lk);

    /* The cipher consumes the session key in AES order. */
    uint8_t skd[16], block[16], ecb[16];
    for (unsigned i = 0; i < 8; ++i) {
        skd[i] = 0x64 + i;
        skd[8 + i] = 0x74 + i;
    }
    reverse(block, skd, sizeof block);
    CHECK(!sle_aes128_encrypt_block(tag, block, ecb));
    is_hex(ecb, sizeof ecb, v_sk_ecb);
    CHECK(!sle_aes_cmac(tag, block, sizeof block, p->cipher.key));
    is_hex(p->cipher.key, sizeof p->cipher.key, v_sk);
    for (unsigned i = 0; i < 4; ++i) {
        p->cipher.iv[i] = (0x60 + i) ^ (uint8_t)(p->cfg.sync_low32 >> (8 * i));
        p->cipher.iv[4 + i] = 0x70 + i;
    }
    is_hex(p->cipher.iv, sizeof p->cipher.iv, v_iv);
}

static int zero(const void *v, size_t n) {
    const uint8_t *b = v;
    for (size_t i = 0; i < n; i++)
        if (b[i])
            return 0;
    return 1;
}
static void failed(const sle_pair_t *p, int err) {
    CHECK(p->state == SLE_PAIR_FAILED && p->error == err && !p->secure);
    CHECK(zero(p->private_be, 32) && zero(p->dh_le, 32) && zero(p->link_key, 16));
    CHECK(zero(p->expected_dh, 16) && zero(&p->cipher, sizeof p->cipher));
}

static void plain_counter_api(void) {
    sle_pair_t p;
    sle_pair_config_t c = config();
    c.variant = SLE_PAIR_V_COUNT_PLAIN | 0x80u;
    CHECK(sle_pair_init(&p, &c) == SLE_PAIR_ERR_ARGUMENT);
    c.variant = 0x400u;
    CHECK(sle_pair_init(&p, &c) == SLE_PAIR_ERR_ARGUMENT);
    c.variant = SLE_PAIR_V_COUNT_PLAIN | SLE_PAIR_V_KDF_ECB;
    CHECK(!sle_pair_init(&p, &c));
    CHECK(sle_pair_seed_plain_counters(&p, 5, 7) == SLE_PAIR_ERR_STATE);
    p.state = SLE_PAIR_WAIT_SECURITY_ACK;
    p.secure = 1;
    CHECK(sle_pair_seed_plain_counters(&p, 5, SLE_PAIR_COUNTER_LIMIT) == SLE_PAIR_ERR_COUNTER);
    CHECK(!p.cipher.counters_seeded && !p.cipher.tx_next && !p.cipher.rx_next);
    CHECK(!sle_pair_seed_plain_counters(&p, 5, 7));
    CHECK(p.cipher.tx_next == 5 && p.cipher.rx_next == 7);
    CHECK(sle_pair_seed_plain_counters(&p, 0, 0) == SLE_PAIR_ERR_STATE);
    CHECK(p.cipher.tx_next == 5 && p.cipher.rx_next == 7);
    sle_pair_clear(&p);
    for (unsigned v = 0; v <= SLE_PAIR_V_KDF_ECB; v += SLE_PAIR_V_KDF_ECB) {
        c.variant = v;
        CHECK(!sle_pair_init(&p, &c));
        p.state = SLE_PAIR_WAIT_SECURITY_ACK;
        p.secure = 1;
        CHECK(sle_pair_seed_plain_counters(&p, 5, 7) == SLE_PAIR_ERR_STATE);
        CHECK(!p.cipher.tx_next && !p.cipher.rx_next);
    }
    sle_pair_clear(&p);
}

static void external_owner(void) {
    sle_pair_config_t cfg = config();
    sle_pair_t p;
    CHECK(!sle_pair_init(&p, &cfg));
    p.state = SLE_PAIR_WAIT_SECURITY_ACK;
    p.secure = 1;
    derive_material(&p);
    sle_pair_t initial = p;
    sle_pair_material_t material;
    CHECK(!sle_pair_handoff(&p, &material));
    is_hex(material.key, 16, v_sk);
    is_hex(material.iv, 8, v_iv);
    CHECK(!material.tx_next && !material.rx_next && material.tx_direction == 1
          && !material.rx_direction);
    CHECK(zero(p.cipher.key, 16) && zero(p.cipher.iv, 8));
    CHECK(sle_pair_handoff(&p, &material) == SLE_PAIR_ERR_STATE
          && zero(&material, sizeof material));
    uint8_t start[3] = {7, 0, 0};
    CHECK(p.external_cipher && zero(&p.cipher, sizeof p.cipher));
    CHECK(!sle_pair_external_start_sent(&p));
    CHECK(!sle_pair_external_start_sent(&p));
    CHECK(!sle_pair_observe_counters(&p, 1, 1));
    int pairing;
    CHECK(!sle_pair_on_authenticated_control(&p, ta, start, 3, 109, &pairing) && pairing);
    CHECK(p.state == SLE_PAIR_ENCRYPTED && !p.plain_rx_len);
    CHECK(!sle_pair_external_start_sent(&p));
    uint8_t generic[3] = {0x0a, 0, 0};
    CHECK(!sle_pair_on_authenticated_control(&p, ta, generic, 3, 110, &pairing) && !pairing);
    CHECK(!sle_pair_observe_counters(&p, SLE_PAIR_COUNTER_LIMIT, SLE_PAIR_COUNTER_LIMIT));
    CHECK(sle_pair_observe_counters(&p, 1, 1) == SLE_PAIR_ERR_COUNTER);
    failed(&p, SLE_PAIR_ERR_COUNTER);
    p = initial;
    sle_pair_clear(&initial);
    p.cfg.variant = SLE_PAIR_V_COUNT_PLAIN;
    CHECK(sle_pair_handoff(&p, &material) == SLE_PAIR_ERR_STATE);
    CHECK(!sle_pair_seed_plain_counters(&p, 5, 7));
    CHECK(!sle_pair_handoff(&p, &material));
    CHECK(material.tx_next == 5 && material.rx_next == 7);
    CHECK(sle_pair_on_authenticated_control(&p, ta, start, 3, 109, &pairing) == SLE_PAIR_ERR_STATE);
    failed(&p, SLE_PAIR_ERR_STATE);
    sle_pair_clear(&p);
    memset(&material, 0, sizeof material);
    puts("PL cipher handoff/startup/counter mirror/no software CCM: PASS");
}

int main(void) {
    plain_counter_api();
    external_owner();
    printf("test_sle_pair: %u checks PASS\n", checks);
    return 0;
}
