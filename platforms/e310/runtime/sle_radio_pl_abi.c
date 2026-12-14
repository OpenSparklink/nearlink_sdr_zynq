/* SPDX-License-Identifier: AGPL-3.0-only */
#include "sle_radio_pl_io.h"

/* Single-owner RX mirror. A zero connection means no binding yet. */
static struct lmac_rx_state {
    unsigned long long bound, last_seq;
    unsigned char last_bits;
    bool tx, rx;
} mirror;

void sle_lmac_rx_mirror_initialize(void) {
    mirror = (struct lmac_rx_state){0};
}

/* Report the committed PL state even on errors (-1) and repeated FETCH (0).
 * Only a new snapshot (1) can deliver data. */
void sle_lmac_rx_mirror(unsigned long long connection,
                        bool install,
                        bool initial_sn,
                        bool initial_nesn,
                        bool valid,
                        unsigned long long sequence,
                        unsigned char bits,
                        signed char *status,
                        bool *tx_sn,
                        bool *rx_nesn,
                        unsigned long long *applied_seq,
                        bool *deliver) {
    *status = 0;
    *deliver = false;
    if (install) {
        if (mirror.bound != 0 || connection == 0 || valid) {
            *status = -1;
        } else {
            mirror.bound = connection;
            mirror.tx = initial_sn;
            mirror.rx = initial_nesn;
        }
    } else if (mirror.bound == 0 || connection != mirror.bound) {
        *status = -1;
    } else if (valid) {
        const bool is_new = (bits & 0x04) != 0;
        const bool is_duplicate = (bits & 0x08) != 0;
        if ((bits & 0xf0) != 0 || (is_new && is_duplicate) || sequence == 0) {
            *status = -1;
        } else if (sequence == mirror.last_seq) {
            *status = bits == mirror.last_bits ? 0 : -1;
        } else if (mirror.last_seq == UINT64_MAX || sequence != mirror.last_seq + 1) {
            *status = -1;
        } else {
            /* Header-only updates also carry the owner's post-commit SN/NESN. */
            mirror.last_seq = sequence;
            mirror.last_bits = bits;
            mirror.tx = (bits & 0x01) != 0;
            mirror.rx = (bits & 0x02) != 0;
            *deliver = is_new;
            *status = 1;
        }
    }
    *tx_sn = mirror.tx;
    *rx_nesn = mirror.rx;
    *applied_seq = mirror.last_seq;
}

sle_pl_lmac_mirror sle_pl_mirror_provider(void) {
    return sle_lmac_rx_mirror;
}

void sle_pl_mirror_initialize(void) {
    sle_lmac_rx_mirror_initialize();
}

void sle_pl_mirror_install(uint64_t connection) {
    signed char status;
    bool tx_sn, rx_nesn, deliver;
    unsigned long long sequence;
    sle_pl_mirror_initialize();
    sle_lmac_rx_mirror(connection,
                       true,
                       false,
                       false,
                       false,
                       0,
                       0,
                       &status,
                       &tx_sn,
                       &rx_nesn,
                       &sequence,
                       &deliver);
}
