/* SPDX-License-Identifier: AGPL-3.0-only */
/* Experimental T-side WS63 Just Works profile. Offline verified, not RF
 * verified. Serialized owner API; key generation before radio, ECDH through
 * work API. No I/O, threads or time source. Each new connection needs
 * init+prepare. Caller derives duplicate/retx from ARQ BEFORE changing it. rx
 * authenticates first; only success/verified duplicate may affect ARQ. Empty
 * frames bypass these APIs and never affect counters. Plain controls also share
 * ARQ counts.
 */
#ifndef TERMINAL_PAIR_T_H
#define TERMINAL_PAIR_T_H
#include "sle_pair.h"
typedef enum {
    TERMINAL_T_IDLE,
    TERMINAL_T_READY,
    TERMINAL_T_WAIT_PUBLIC,
    TERMINAL_T_WAIT_WORK,
    TERMINAL_T_WAIT_RA,
    TERMINAL_T_WAIT_DH,
    TERMINAL_T_WAIT_SECURITY,
    TERMINAL_T_WAIT_START,
    TERMINAL_T_WAIT_START_TX,
    TERMINAL_T_ENCRYPTED,
    TERMINAL_T_FAILED
} terminal_pair_t_state;
typedef struct {
    /* variant: SLE_PAIR_PROFILE_WS63 (1.10.102 single-block AES session key)
   * or SLE_PAIR_V_COUNT_PLAIN alone (1.10.108 AES-CMAC session key). */
    sle_pair_config_t cfg;
    terminal_pair_t_state state;
    int error, active, work_taken, rx_secure, tx_secure, external_cipher;
    uint64_t start_ms, step_ms, now_ms, tx_next, rx_next;
    uint8_t private_be[32], public_le[64], g_public[64], dh[32];
    uint8_t ra[16], rb[16], lk[16], expected_g[16], t_check[16];
    uint8_t giv[12], tiv[12], cookie[16], key[16], iv[8];
    sle_pair_pdu_t queue[4];
    unsigned head, count;
    uint8_t tx_plain[SLE_PAIR_PLAIN_MAX], tx_wire[SLE_PAIR_WIRE_MAX];
    size_t tx_len, tx_wire_len;
    uint8_t tx_sn, tx_type;
    int tx_valid, tx_submitted, tx_cached_secure;
    uint8_t rx_wire[SLE_PAIR_WIRE_MAX];
    size_t rx_len;
    uint8_t rx_sn, rx_type;
    int rx_valid, rx_cached_secure, rx_pair;
    uint8_t g_io;
} terminal_pair_t;
#endif
