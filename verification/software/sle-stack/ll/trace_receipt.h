/* SPDX-License-Identifier: AGPL-3.0-only */
/* Offline raw-header traces predate the LMAC receipt fields. Project one
 * observation from the trace, leaving all link state updates to the owner. */
#ifndef TRACE_RECEIPT_H
#define TRACE_RECEIPT_H
#include "sle_link.h"

static inline void trace_receive(sle_link_t *link, const sle_link_rx_t *input,
                                 sle_link_rx_out_t *out) {
    sle_link_rx_t rx = *input;
    if (rx.kind == SLE_RX_OK || rx.kind == SLE_RX_BODYFAIL) {
        int fresh = rx.kind == SLE_RX_OK && !rx.empty && rx.sn == link->arq.rx_nesn;
        int duplicate = rx.kind == SLE_RX_OK && !rx.empty && !fresh;
        rx.lmac_valid = 1;
        rx.lmac_acked = link->arq.has_cur && link->cur_sent && rx.nesn != link->arq.tx_sn;
        rx.lmac_bits = (link->arq.tx_sn ^ rx.lmac_acked)
                     | ((link->arq.rx_nesn ^ fresh) << 1) | (fresh << 2) | (duplicate << 3);
    }
    sle_link_on_rx(link, &rx, out);
}
#endif
