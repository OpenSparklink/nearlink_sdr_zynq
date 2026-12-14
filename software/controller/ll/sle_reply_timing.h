/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_REPLY_TIMING_H
#define SLE_REPLY_TIMING_H
#include <stdint.h>
/* All inputs use one sample rate. RX sync and TX head are distinct domains;
 * offset maps TX sync -> RX sync. No host time is an RF timestamp. */
typedef struct {
    int64_t rx_sync, frame_air, gap, slot;
    int64_t cal_offset, sync_in_wave, tx_head;
} sle_reply_timing_in;
typedef struct {
    int64_t rx_target, tx_start, queue_margin;
} sle_reply_timing_out;
enum {
    SLE_REPLY_TIMING_OK = 0,
    SLE_REPLY_TIMING_LATE = 1,
    SLE_REPLY_TIMING_RANGE = -1
};
int sle_reply_first_slot(const sle_reply_timing_in *in, sle_reply_timing_out *out);
#endif
