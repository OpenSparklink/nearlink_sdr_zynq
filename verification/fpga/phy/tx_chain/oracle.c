/* SPDX-License-Identifier: AGPL-3.0-only
 * Finite frame composition using unmodified C primitives. CRC24 A2 is also
 * compared with the existing complete C encoder. CRC32 composition here is
 * new test glue, NOT an assertion that the production encoder supports it.
 */
#include "sle_phy.h"
#include "sle_gfsk.h"
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <stdlib.h>

static uint8_t bits[16472], alternate[16472], payload[2047], plain[16576], white[16576];
static uint8_t burst[16472 + 10];
static int16_t iq[67000 * 2];

static FILE *create(const char *dir, const char *name, const char *ext) {
    char p[4096];
    if (snprintf(p, sizeof p, "%s/%s.%s", dir, name, ext) >= (int)sizeof p)
        exit(2);
    FILE *f = fopen(p, "wx");
    if (!f) {
        perror(p);
        exit(3);
    }
    return f;
}
static void save_bits(const char *dir, const char *name, size_t n) {
    FILE *f = create(dir, name, "bits");
    for (size_t j = 0; j < n; j++)
        fprintf(f, "%x\n", bits[j]);
    if (fclose(f))
        exit(4);
}
static void save_wave(const char *dir, const char *name, size_t n) {
    sle_gfsk_cfg_t cfg;
    sle_gfsk_default(&cfg, 4000000);
    size_t nb = sle_gfsk_with_preamble(bits, n, burst, sizeof burst);
    size_t ns = sle_gfsk_mod(&cfg, burst, nb, 0.0, iq, 67000);
    if (!n || !nb || ns != n * 4 + 56)
        exit(5);
    save_bits(dir, name, n);
    FILE *f = create(dir, name, "iq");
    for (size_t j = 0; j < ns; j++)
        fprintf(f, "%04x%04x\n", (unsigned)(uint16_t)iq[2 * j], (unsigned)(uint16_t)iq[2 * j + 1]);
    if (fclose(f))
        exit(6);
}
int main(int argc, char **argv) {
    if (argc == 3 && !strcmp(argv[2], "broadcast")) {
        const unsigned lengths[] = {0, 12, 255};
        for (unsigned c = 0; c < 3; c++) {
            unsigned len = lengths[c];
            for (unsigned j = 0; j < len; j++)
                payload[j] = (uint8_t)(j * 29 + len);
            size_t n = sle_encode_broadcast(bits, payload, len, 77, 3, 1, 0);
            char name[32];
            snprintf(name, sizeof name, "case%u", len);
            save_wave(argv[1], name, n);
        }
        return 0;
    }
    if (argc != 2)
        return 1;
    unsigned lengths[] = {1, 12, 2047};
    unsigned lids[] = {0x66a275, 0x123456, 0x654321};
    for (unsigned width = 24; width <= 32; width += 8)
        for (unsigned c = 0; c < 3; c++) {
            unsigned len = lengths[c], lid = lids[c], seed = 77 + c;
            uint32_t init = 0xa91234efU + (c * 0x01234567U);
            uint32_t info = (len << 9) | 0x6aU; /* pkt=2,empty=0,SN=1,NESN=0,flow=1,mgmt=1,RFU=0 */
            for (unsigned j = 0; j < len; j++)
                payload[j] = (uint8_t)(j * 29 + len);
            sle_sync_from_lid(lid, bits);
            sle_u32_to_bits_lsb(info, 20, plain);
            uint32_t hc =
                sle_crc_bits(plain, 20, 12, SLE_CRC12_POLY, sle_bits_to_u32_lsb(bits, 32) & 0xfff);
            sle_crc_to_bits(hc, 12, plain + 20);
            sle_bytes_to_bits_lsb(payload, len, plain + 32);
            uint32_t bc = sle_crc_bits(plain + 32,
                                       len * 8,
                                       width,
                                       width == 24 ? SLE_CRC24_POLY : 0x04c11db7U,
                                       width == 24 ? (init & 0xffffffU) : init);
            sle_crc_to_bits(bc, width, plain + 32 + len * 8);
            size_t pn = 32 + len * 8 + width, n = 32 + pn;
            sle_whitening_bits(white, pn, seed);
            sle_xor_bits(bits + 32, plain, white, pn);
            if (width == 24) {
                sle_connect_config_t cfg = {lid, seed, SLE_CRC_TYPE_24, init, 2047};
                size_t actual = sle_encode_connect_config(alternate,
                                                          sizeof alternate,
                                                          payload,
                                                          len,
                                                          &cfg,
                                                          2,
                                                          0,
                                                          1,
                                                          0,
                                                          1,
                                                          1,
                                                          0);
                if (actual != n || memcmp(bits, alternate, n))
                    return 7;
            }
            char name[32];
            snprintf(name, sizeof name, "a2_%u_%u", width, len);
            save_bits(argv[1], name, n);
            FILE *f = create(argv[1], name, "payload");
            for (unsigned j = 0; j < len; j++)
                fprintf(f, "%02x\n", payload[j]);
            if (fclose(f))
                return 8;
            printf("%s 1 %u %05x %02x %06x %u %08x %zu\n",
                   name,
                   len,
                   info,
                   seed,
                   lid,
                   width == 32,
                   init,
                   n);
            if (width == 32 && len == 2047)
                save_wave(argv[1], "wave_long", n);
        }
    size_t n = sle_encode_broadcast(bits, payload, 0, 77, 3, 1, 0);
    save_bits(argv[1], "a1_empty", n);
    printf("a1_empty 0 0 0000b 4d 000000 0 00000000 %zu\n", n);
    /* Empty A2 = sync+header+CRC12, no data part or body CRC (D-A2-CRC,
     * inferred from GB/T46803.1 6.2.3 and T/XS10002 TV215). Cross-checked
     * with the C decoder. */
    {
        unsigned lid = 0x66a275, seed = 77;
        uint32_t info = 0x7eU; /* pkt=2,empty=1,SN=1,NESN=1,flow=1,mgmt=1,len=0 */
        sle_sync_from_lid(lid, bits);
        sle_u32_to_bits_lsb(info, 20, plain);
        uint32_t hc =
            sle_crc_bits(plain, 20, 12, SLE_CRC12_POLY, sle_bits_to_u32_lsb(bits, 32) & 0xfff);
        sle_crc_to_bits(hc, 12, plain + 20);
        sle_whitening_bits(white, 32, seed);
        sle_xor_bits(bits + 32, plain, white, 32);
        sle_frame_t f;
        if (sle_decode_connect(bits, 64, bits, &f) != SLE_DECODE_OK || !f.conn_empty || f.length
            || f.has_crc24 || f.total_bits_from_sync != 64)
            return 10;
        save_bits(argv[1], "a2_empty", 64);
        printf("a2_empty 1 0 %05x %02x %06x 0 a91234ef 64\n", info, seed, lid);
    }
    for (unsigned j = 0; j < 12; j++)
        payload[j] = (uint8_t)(j * 29 + 12);
    n = sle_encode_broadcast(bits, payload, 12, 77, 3, 1, 0);
    save_wave(argv[1], "wave_default", n);
    return ferror(stdout) ? 9 : 0;
}
