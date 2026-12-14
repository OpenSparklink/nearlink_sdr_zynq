/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_RADIO_CORE_H
#define SLE_RADIO_CORE_H
#include "sle_wave.h"
#include "sle_g_timing.h"
/* TX retune -> submit -> RX retune. RX needs to precede the earliest
 * acceptable response preamble, not the request or its leakage. Budgets are
 * conservative admission limits, not guarantees about Linux scheduling. */
int64_t radio_access_lead_for_config(unsigned block, unsigned depth);
int64_t radio_access_response_lead_for_block(int need_tx_retune, unsigned block);
typedef struct {
    int valid, count;
    int64_t offset, last_sample;
} radio_cal;
int radio_cal_observe(radio_cal *c, int64_t tx_sync, int64_t rx_sync);
int radio_cal_fresh(const radio_cal *c, int64_t now_sample, int64_t ttl_samples);
void radio_cal_clear(radio_cal *c);

int radio_tx_index(const radio_cal *cal, int64_t rx_sync, int64_t tx_head, int64_t *start);

#endif
