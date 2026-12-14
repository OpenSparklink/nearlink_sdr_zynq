/* SPDX-License-Identifier: AGPL-3.0-only */
/* Synthetic RF diagnostic payload and the software frame encoder. */
#include "sle_phy.h"
#include <stdio.h>
#include <stdlib.h>

#define LID 0x66a275U
#define SEED 0x4cU
#define INIT24 0x00a5c3e1U
#define PREFIX 10U

static uint8_t pattern(unsigned i, uint32_t tag, unsigned id) {
    static const uint8_t magic[4] = {'S', 'L', 'E', 'F'};
    if (i < 4)
        return magic[i];
    if (i < 8)
        return (uint8_t)(tag >> (8 * (i - 4)));
    if (i < PREFIX)
        return (uint8_t)(id >> (8 * (i - 8)));
    return (uint8_t)((73U * i) ^ (i >> 3) ^ (i >> 8) ^ 0x5aU ^ (29U * id) ^ (tag >> (8 * (i & 3))));
}

int main(int argc, char **argv) {
    if (argc != 2)
        return 2;
    unsigned trial = (unsigned)strtoul(argv[1], NULL, 10);
    if (trial != 1 && trial != 2)
        return 2;
    unsigned length = trial == 1 ? 256 : 2047;
    uint8_t payload[2047], bits[16472];
    const uint32_t tag = 0xe0144001u;
    for (unsigned i = 0; i < length; ++i)
        payload[i] = pattern(i, tag, trial);
    sle_connect_config_t cfg = {.lid = LID,
                                .white_seed = SEED,
                                .crc_type = SLE_CRC_TYPE_24,
                                .crc_init = INIT24,
                                .max_payload_bytes = 2047};
    size_t count = sle_encode_connect_config(bits,
                                             sizeof bits,
                                             payload,
                                             length,
                                             &cfg,
                                             0,
                                             0,
                                             trial & 1u,
                                             0,
                                             0,
                                             0,
                                             0);
    if (count != 88 + 8 * length)
        return 3;
    printf("%u %u %u %u %u %u %zu\n",
           trial,
           length,
           LID,
           SEED,
           INIT24,
           (length << 9) | ((trial & 1u) << 3),
           count);
    for (unsigned i = 0; i < length; ++i)
        printf("%02x", payload[i]);
    putchar('\n');
    for (size_t i = 0; i < count; ++i)
        putchar('0' + bits[i]);
    putchar('\n');
    return ferror(stdout) ? 4 : 0;
}
