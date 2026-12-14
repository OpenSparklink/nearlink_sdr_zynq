/* SPDX-License-Identifier: AGPL-3.0-only */
/* Connected-frame matching for the reference PHY. */
#ifndef SLE_LL_CONN_H
#define SLE_LL_CONN_H
#include <stdint.h>
#include "sle_demod.h"
#include "sle_link.h"
#include "sle_sample.h"
#include "sle_result.h"

int radio_reply_matches(const sle_link_tx_t *tx,
                        const sle_conn_sched_t *s,
                        const sle_found_frame_t *f,
                        int64_t *error_samples);

#endif
