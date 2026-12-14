/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef PAIRING_RUNTIME_H
#define PAIRING_RUNTIME_H
#include "sle_pair.h"
#include "sle_link.h"

#define PAIRING_TX_MAX 255u /* PL LMAC wire limit, including MIC */
#define PAIRING_TX_SLOTS 8u
typedef struct {
    uint8_t data[PAIRING_TX_SLOTS][PAIRING_TX_MAX];
    unsigned used[PAIRING_TX_SLOTS];
} pairing_tx_store;
typedef struct {
    uint8_t plain[SLE_PAIR_WIRE_MAX];
    int pair_control, protected_frame, duplicate, mic; /* mic: 0 N/A, 1 OK, -1 bad */
    uint16_t opcode;
} pairing_rx;

#endif
