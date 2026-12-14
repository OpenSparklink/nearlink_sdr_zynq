/* SPDX-License-Identifier: AGPL-3.0-only */
/* Decode 1M connection frames from interleaved little-endian IQ16.
 * Usage: sle_capture_scan IQ_FILE FS_HZ LO_HZ LID_HEX CRC_INIT [CHANNEL_MHZ [--include-empty]]
 * LID/CRC come from this connection's access indication. Seed follows CRC12.
 */
#include "../../software/controller/phy/sle_demod.h"
#include <errno.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t last;
    int have_last;
    int include_empty;
} channel_output;
static void frame(const sle_found_frame_t *f, void *opaque) {
    channel_output *out = opaque;
    if (!f->frame.crc12_ok || !f->frame.crc24_ok
        || (!f->frame.payload_len && (!out->include_empty || !f->frame.conn_empty)))
        return;
    if (out->have_last && f->sample_index >= out->last && f->sample_index - out->last < 32)
        return;
    out->last = f->sample_index;
    out->have_last = 1;
    printf("{\"sample\":%" PRIu64
           ",\"mhz\":%d,\"seed\":%u,\"sn\":%u,\"nesn\":%u,\"length\":%u,\"payload\":\"",
           f->sample_index,
           f->channel_mhz,
           f->frame.seed,
           f->frame.conn_sn,
           f->frame.conn_nesn,
           f->frame.payload_len);
    for (size_t i = 0; i < f->frame.payload_len; i++)
        printf("%02x", f->frame.payload[i]);
    puts("\"}");
}
static unsigned long number(const char *s, int base, unsigned long max) {
    char *end;
    errno = 0;
    unsigned long v = strtoul(s, &end, base);
    if (errno || end == s || *end || *s == '-' || v > max) {
        fprintf(stderr, "Invalid number: %s\n", s);
        exit(2);
    }
    return v;
}
int main(int argc, char **argv) {
    if (argc < 6 || argc > 8 || (argc == 8 && strcmp(argv[7], "--include-empty"))) {
        fprintf(stderr,
                "Usage: %s IQ_FILE FS_HZ LO_HZ LID_HEX CRC_INIT "
                "[CHANNEL_MHZ [--include-empty]]\n",
                argv[0]);
        return 2;
    }
    unsigned long fs = number(argv[2], 10, 16000000), lo = number(argv[3], 10, 2500000000UL);
    uint32_t lid = number(argv[4], 16, 0xffffff), crc = number(argv[5], 0, UINT32_MAX);
    unsigned requested = argc >= 7 ? number(argv[6], 10, 2480) : 0;
    if (fs < 2000000 || fs % 1000000 || lo < 2400000000UL || (requested && requested < 2402))
        return 2;
    FILE *in = fopen(argv[1], "rb");
    if (!in) {
        perror(argv[1]);
        return 1;
    }
    sle_demod_channel_t *channels = calloc(16, sizeof(*channels));
    channel_output outputs[16] = {0};
    int count = 0;
    if (!channels) {
        fclose(in);
        return 1;
    }
    for (int mhz = 2402; mhz <= 2480; mhz++) {
        double offset = mhz * 1000000.0 - lo;
        if ((requested && requested != (unsigned)mhz) || offset <= -(double)fs / 2 + 500000
            || offset >= (double)fs / 2 - 500000)
            continue;
        sle_connect_config_t cfg = {.lid = lid,
                                    .crc_type = SLE_CRC_TYPE_24,
                                    .crc_init = crc,
                                    .max_payload_bytes = 255};
        if (sle_demod_channel_init(&channels[count], fs, offset, mhz, frame, &outputs[count])
            || sle_demod_add_connect_config_target(&channels[count], &cfg, 2)) {
            fclose(in);
            free(channels);
            return 1;
        }
        channels[count].targets[0].auto_white_seed = 1;
        outputs[count].include_empty = argc == 8;
        count++;
    }
    if (!count) {
        fprintf(stderr, "No channel inside capture bandwidth\n");
        fclose(in);
        free(channels);
        return 2;
    }
    int16_t iq[8192 * 2];
    uint64_t sample = 0;
    size_t bytes;
    while ((bytes = fread(iq, 1, sizeof(iq), in))) {
        if (bytes % 4) {
            fprintf(stderr, "Truncated IQ sample\n");
            fclose(in);
            free(channels);
            return 1;
        }
        for (int c = 0; c < count; c++)
            sle_demod_channel_process(&channels[c], iq, bytes / 4, sample);
        sample += bytes / 4;
    }
    int failed = ferror(in);
    fclose(in);
    for (int c = 0; c < count; c++)
        sle_demod_channel_finish(&channels[c]);
    free(channels);
    fprintf(stderr, "samples=%" PRIu64 " channels=%d\n", sample, count);
    return failed ? 1 : 0;
}
