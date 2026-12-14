/* SPDX-License-Identifier: AGPL-3.0-only */
/* Synthetic A2 bit-layer helper. Production frame C supports CRC24 only. */
#include "sle_phy.h"
#include <stdio.h>
#include <string.h>

#ifndef FRAME_RX_MIDDLE_LENGTH
#define FRAME_RX_MIDDLE_LENGTH 12
#endif

#ifdef FRAME_RX_CONFIG_BOUNDS
int main(void) {
    unsigned lid, seed, crc_type, limit;
    int fields;
    while ((fields = scanf("%x %u %u %u", &lid, &seed, &crc_type, &limit)) == 4) {
        sle_connect_config_t cfg = {.lid = lid,
                                    .white_seed = (uint8_t)seed,
                                    .crc_type = (sle_crc_type_t)crc_type,
                                    .crc_init = 0x551234,
                                    .max_payload_bytes = (uint16_t)limit};
        uint8_t sync[32];
        sle_sync_from_lid(lid, sync);
        printf("%x %u %u %u %u %08x\n",
               lid,
               seed,
               crc_type,
               limit,
               (unsigned)sle_connect_config_validate(&cfg),
               sle_bits_to_u32_lsb(sync, 32));
    }
    return fields == EOF && !ferror(stdin) && !ferror(stdout) ? 0 : 1;
}
#else
int main(void) {
    static const unsigned lengths[9] = {1,
                                        FRAME_RX_MIDDLE_LENGTH,
                                        2047,
                                        1,
                                        FRAME_RX_MIDDLE_LENGTH,
                                        2047,
                                        0,
                                        0,
                                        FRAME_RX_MIDDLE_LENGTH};
    uint8_t payload[2047], bits[16472], plain[16440], white[16440], check[16472];
    for (unsigned k = 0; k < 9; ++k) {
        unsigned conn = k != 8, wide = (k >= 3 && k <= 5) || k == 7;
        unsigned len = lengths[k], empty = k == 6, seed = wide ? 91 : 77;
        uint32_t lid = conn ? (wide ? 0x123456 : 0x66a275) : 0xffffff;
        uint32_t init = conn ? (wide ? 0xd3a51234u : 0xa1551234u) : 0x555555;
        uint32_t info = conn ? ((len << 9) | 0x7a | (empty << 2)) : ((len << 12) | 11);
        unsigned width = wide ? 32 : 24;
        for (unsigned j = 0; j < len; ++j)
            payload[j] = (uint8_t)(j * 29 + k * 17 + len);
        sle_sync_from_lid(lid, bits);
        sle_u32_to_bits_lsb(info, 20, plain);
        uint32_t hcrc = sle_crc_bits(plain, 20, 12, 0x80f, sle_bits_to_u32_lsb(bits, 32) & 0xfff);
        sle_crc_to_bits(hcrc, 12, plain + 20);
        sle_bytes_to_bits_lsb(payload, len, plain + 32);
        uint32_t crc = sle_crc_bits(plain + 32, len * 8, width, wide ? 0x04c11db7 : 0x65b, init);
        sle_crc_to_bits(crc, width, plain + 32 + len * 8);
        unsigned n = 32 + len * 8 + width;
        sle_whitening_bits(white, n, (uint8_t)seed);
        for (unsigned j = 0; j < n; ++j)
            bits[32 + j] = plain[j] ^ white[j];
        n += 32;
        sle_connect_config_t cfg = {.lid = lid,
                                    .white_seed = (uint8_t)seed,
                                    .crc_type = wide ? SLE_CRC_TYPE_32 : SLE_CRC_TYPE_24,
                                    .crc_init = init,
                                    .max_payload_bytes = 2047};
        if (conn && !wide && len) {
            size_t got = sle_encode_connect_config(check,
                                                   sizeof check,
                                                   payload,
                                                   len,
                                                   &cfg,
                                                   2,
                                                   0,
                                                   1,
                                                   1,
                                                   1,
                                                   1,
                                                   0);
            if (got != n || memcmp(check, bits, n))
                return 1;
        } else if (!conn) {
            size_t got = sle_encode_broadcast(check, payload, len, (uint8_t)seed, 3, 1, 0);
            if (got != n || memcmp(check, bits, n))
                return 2;
        }
        if (wide && sle_connect_config_validate(&cfg) != SLE_DECODE_UNSUPPORTED_CRC)
            return 3;
        printf("%u %u %u %u %u %06x %u %08x %05x %u ",
               k,
               conn,
               wide,
               len,
               empty,
               lid,
               seed,
               init,
               info,
               n);
        for (unsigned j = 0; j < n; ++j)
            putchar('0' + bits[j]);
        putchar('\n');
    }
    return ferror(stdout) ? 4 : 0;
}
#endif
