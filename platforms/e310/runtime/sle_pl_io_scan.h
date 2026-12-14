/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_PL_IO_SCAN_H
#define SLE_PL_IO_SCAN_H
#include "sle_pl_io_rx.h"
#include "sle_demod.h"
typedef struct {
    sle_demod_channel_t demod;
    uint64_t epoch, records, next_sequence, base;
    int failed, allow_initial_prefix;
} sle_pl_io_scan;
/* New init is a new demod/session; no TX renderer or full-duplex radio path. */
int sle_pl_io_scan_init(sle_pl_io_scan *scan,
                        uint64_t epoch,
                        int mhz,
                        unsigned seed,
                        sle_frame_cb_t callback,
                        void *user);
int sle_pl_io_scan_set_initial_prefix(sle_pl_io_scan *scan, int enable);
/* Input must be a successfully decoded record, not unverified device bytes. */
int sle_pl_io_scan_iq(sle_pl_io_scan *scan, const int16_t *iq, const sle_pl_io_meta *meta);
/* Explicit process settings, applied and read back before device access.
 * cpu=-1 / priority=0 leave the respective setting untouched. No fallback. */
int sle_pl_io_scan_schedule(int cpu, int priority);
#endif
