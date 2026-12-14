/* SPDX-License-Identifier: AGPL-3.0-only */
/* test_sle_crypto.c - checks of the sle_crypto wrappers over Mbed TLS 3.6.7.
 *
 * 1. The Mbed TLS self-tests of every enabled module (their NIST/RFC
 *    vectors live in the unmodified upstream sources).
 * 2. Wrapper behaviour: ECDH agreement between two fresh key pairs, public
 *    key recomputation, invalid-point rejection, CCM round trip with the
 *    SLE parameters (4-byte MIC, 13-byte nonce) and tamper detection, CMAC
 *    consistency across message lengths.
 */
#include <stdio.h>
#include <string.h>

#include "sle_crypto.h"

static int fails, checks;
#define CHECK(c)                                                                                   \
    do {                                                                                           \
        checks++;                                                                                  \
        if (!(c)) {                                                                                \
            fails++;                                                                               \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #c);                           \
        }                                                                                          \
    } while (0)

static void test_ecdh(void) {
    uint8_t da[32], ax[32], ay[32], db[32], bx[32], by[32], sa[32], sb[32], rx[32], ry[32];
    for (int round = 0; round < 5; round++) {
        CHECK(sle_p256_keygen(da, ax, ay) == 0);
        CHECK(sle_p256_keygen(db, bx, by) == 0);
        CHECK(sle_p256_valid_point(ax, ay) && sle_p256_valid_point(bx, by));
        CHECK(sle_p256_public_key(da, rx, ry) == 0 && !memcmp(rx, ax, 32) && !memcmp(ry, ay, 32));
        CHECK(sle_p256_ecdh(da, bx, by, sa) == 0);
        CHECK(sle_p256_ecdh(db, ax, ay, sb) == 0);
        CHECK(!memcmp(sa, sb, 32));
    }
    uint8_t bad[32];
    memcpy(bad, by, 32);
    bad[31] ^= 1; /* off the curve */
    CHECK(!sle_p256_valid_point(bx, bad));
    CHECK(sle_p256_ecdh(da, bx, bad, sa) != 0);
    uint8_t zero[32] = {0};
    CHECK(sle_p256_public_key(zero, rx, ry) != 0); /* private key 0 rejected */
}

static void test_ccm(void) {
    uint8_t key[16], nonce[13], pt[64], ct[64], out[64], tag[4], aad[1] = {0x00};
    for (int i = 0; i < 16; i++)
        key[i] = (uint8_t)(0x40 + i);
    for (int i = 0; i < 13; i++)
        nonce[i] = (uint8_t)(0xA0 + i);
    for (int i = 0; i < 64; i++)
        pt[i] = (uint8_t)(i * 7 + 3);
    for (size_t len = 0; len <= 64; len += 7) {
        CHECK(sle_aes_ccm_encrypt(key, nonce, 13, aad, 1, pt, len, ct, tag, 4) == 0);
        CHECK(sle_aes_ccm_decrypt(key, nonce, 13, aad, 1, ct, len, tag, 4, out) == 0);
        CHECK(!memcmp(out, pt, len));
        if (len) {
            ct[0] ^= 0x01;
            CHECK(sle_aes_ccm_decrypt(key, nonce, 13, aad, 1, ct, len, tag, 4, out) != 0);
            ct[0] ^= 0x01;
        }
        tag[3] ^= 0x80;
        CHECK(sle_aes_ccm_decrypt(key, nonce, 13, aad, 1, ct, len, tag, 4, out) != 0);
        tag[3] ^= 0x80;
        nonce[12] ^= 1; /* wrong nonce */
        CHECK(sle_aes_ccm_decrypt(key, nonce, 13, aad, 1, ct, len, tag, 4, out) != 0);
        nonce[12] ^= 1;
    }
    CHECK(sle_aes_ccm_encrypt(key, nonce, 13, aad, 1, pt, 16, ct, tag, 3) != 0); /* odd tag */
}

static void test_cmac_aes(void) {
    uint8_t key[16] = {0}, msg[80], t1[16], t2[16], blk[16] = {0}, e[16];
    for (int i = 0; i < 80; i++)
        msg[i] = (uint8_t)i;
    for (size_t len = 0; len <= 80; len++) {
        CHECK(sle_aes_cmac(key, msg, len, t1) == 0);
        CHECK(sle_aes_cmac(key, msg, len, t2) == 0 && !memcmp(t1, t2, 16));
    }
    CHECK(sle_aes_cmac(key, msg, 16, t1) == 0 && sle_aes_cmac(key, msg, 17, t2) == 0
          && memcmp(t1, t2, 16) != 0);
    CHECK(sle_aes128_encrypt_block(key, blk, e) == 0);
}

int main(void) {
    CHECK(sle_crypto_selftest(1) == 0);
    test_ecdh();
    test_ccm();
    test_cmac_aes();
    printf("test_sle_crypto: %d checks, %d failures\n", checks, fails);
    return fails ? 1 : 0;
}
