/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_PL_IO_RX_H
#define SLE_PL_IO_RX_H
#include <stddef.h>
#include <stdint.h>

/* Legacy record8003 file format, with INIT-anchored sample indices. */
#define SLE_PL_IO_RECORD_BYTES 4160u
#define SLE_PL_IO_SAMPLES 1024u
enum sle_pl_io_error {
    SLE_PL_IO_OK,
    SLE_PL_IO_HEADER,
    SLE_PL_IO_CRC,
    SLE_PL_IO_EPOCH,
    SLE_PL_IO_SEQUENCE,
    SLE_PL_IO_GAP,
    SLE_PL_IO_RANGE,
    SLE_PL_IO_SYSCALL,
    SLE_PL_IO_PROFILE,
    SLE_PL_IO_STATE,
    SLE_PL_IO_DMA
};
typedef struct {
    uint64_t epoch, sequence, first, last;
    uint32_t flags;
    uint64_t base;
} sle_pl_io_meta;
typedef struct {
    uint64_t epoch, next_sequence, records, base;
    uint64_t initial_sequence, initial_first;
    int allow_initial_prefix; /* Explicit pre-read policy; later gaps remain terminal. */
    enum sle_pl_io_error error;
    sle_pl_io_meta last; /* Includes rejected gap identity; never implies delivery. */
} sle_pl_io_record_state;
typedef struct {
    unsigned sample_rate, phy_fir, bist, observe, tx_buffer, gain_manual;
    int32_t gain_mdb; /* RX1 hardwaregain readback, milli-dB. */
    uint64_t rx_lo;
    uint32_t control[4], offset[4], coefficient[4], selection[4];
} sle_pl_io_profile;
void sle_pl_io_record_init(sle_pl_io_record_state *s, uint64_t epoch);
/* Strictly consecutive, seq0 first by default. Explicit allow_initial_prefix
 * accepts only the first validated prefix gap, preserving all source indices. On failure IQ remains untouched and this
 * state is terminal. CRC/header/epoch/gap checks precede any IQ publication. */
int sle_pl_io_record_decode(sle_pl_io_record_state *s,
                            const unsigned char *record,
                            size_t bytes,
                            int16_t iq[SLE_PL_IO_SAMPLES * 2]);
const char *sle_pl_io_error_name(enum sle_pl_io_error error);
/* Read-only register inspection via ADC debugfs address selectors. No register
 * values are written. Requires exclusive privileged ADC/PHY ownership. */
int sle_pl_io_profile_read(const char *sysfs,
                           const char *debugfs,
                           int mhz,
                           sle_pl_io_profile *profile);
#endif
