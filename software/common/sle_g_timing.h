/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef SLE_G_TIMING_H
#define SLE_G_TIMING_H

/* Gateway access budget in 4 MS/s sample blocks. */
#define RADIO_BLOCK 1024
#define RADIO_ACCESS_DEPTH 3
#define RADIO_OFFSET_TOL 8 /* 2 us, including demod symbol-phase quantisation */

/* Allow time for each LO retune in the access budget. */
#define RADIO_ACCESS_TX_RETUNE_US 2300
#define RADIO_ACCESS_RX_RETUNE_US 2300

#endif
