/* SPDX-License-Identifier: AGPL-3.0-only */
#ifndef TERMINAL_RUNTIME_H
#define TERMINAL_RUNTIME_H
#include "pairing_runtime.h"
#include "terminal_pair_t.h"
typedef struct {
    terminal_pair_t pair;
    int rng_fd, initialized, error, bound;
    uint8_t peer[6], wire[SLE_PAIR_WIRE_MAX];
    int tx_cached, tx_secure, tx_business, tx_submitted;
    uint64_t protected_tx_acked, protected_rx, mic_ok, mic_failed;
} terminal_runtime;
/* Bind once after access; permitted only in READY before any RX/TX PDU. */
int terminal_runtime_bind(terminal_runtime *r, const uint8_t g[6], uint32_t sync_low32);
int terminal_runtime_destroy(terminal_runtime *r);
int terminal_runtime_queue(terminal_runtime *r, pairing_tx_store *s, sle_link_t *l);
int terminal_runtime_tx(terminal_runtime *r, sle_link_tx_t *tx);
int terminal_runtime_submitted(terminal_runtime *r, const sle_link_tx_t *tx);
int terminal_runtime_encrypted(const terminal_runtime *r);
/* Consume the authenticated result and counters reported by PL for this link. */
int terminal_runtime_pl_rx(terminal_runtime *r,
                           sle_link_t *l,
                           const sle_link_rx_t *plain,
                           int mic_pass,
                           uint64_t tx_counter,
                           uint64_t rx_counter,
                           sle_link_rx_out_t *out,
                           pairing_rx *scratch,
                           uint64_t now_ms);
#endif
