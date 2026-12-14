/* SPDX-License-Identifier: AGPL-3.0-only */
/* gnode_engine temporary in-process LL/upper boundary. CPU0 only; controller_dispatch replaces the
 * upper implementation with the ordered DLI path. Callbacks are synchronous.
 * Borrowed link/RX data must not be retained. Public link queue calls are
 * allowed; recursive engine, receive, and prepare calls are forbidden. */
#ifndef SLE_LL_UPPER_OPS_H
#define SLE_LL_UPPER_OPS_H
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>
#include "sle_link.h"

/* All callbacks are required except on_peer_frame, which may be NULL. */
typedef struct sle_ll_upper_ops {
    void *ctx;
    /* Begin only after schedule and link allocation succeed. Exactly one
     * terminal follows begin, after final delivery and before link free. */
    void (*begin)(void *ctx, sle_link_t *link);
    /* SP-A, before g_prepare. Upper may queue through the borrowed link's
     * public queue API; it must not recursively run the engine. */
    int (*pre_event)(void *ctx, sle_link_t *link, unsigned valid_frames);
    /* Once, on first matching, witnessed, CRC-valid peer frame (and, when
     * crypto is active, only after authentication), before any payload
     * delivery from that frame. ARQ duplicates can still establish
     * observation; they do not produce duplicate payload delivery. */
    void (*on_link_up)(void *ctx, sle_link_t *link, int64_t peer_ns, int64_t event_k);
    /* gnode_engine G path only: authenticated, ARQ-deduplicated ptype-0 data payload.
     * Bytes live only for this call; upper may queue a response for the next
     * safe point. Control payloads remain in LL during this stage. */
    void (*on_deliver)(void *ctx, sle_link_t *link, uint8_t ptype, const uint8_t *data, size_t len);
    /* Optional: called after an observed peer frame, before acceptance. */
    void (*on_peer_frame)(void *ctx, unsigned valid_frames);
    /* Returns 1 when host business and duration are accepted, 0 otherwise.
     * The callback may set the final human-readable reason on success. */
    int (*accepted)(void *ctx,
                    int64_t first_ns,
                    int64_t last_ns,
                    int64_t now_ns,
                    int64_t supervision_ns,
                    unsigned valid_frames);
    /* Same order as the former conn_g tail. Receives result and link while
     * both are valid; may publish pair/SSAP/acceptance diagnostics. */
    void (*terminal)(void *ctx, sle_link_t *link, int result);
    /* Existing JSONL formatter; callback consumes ap synchronously. */
    void (*trace)(void *ctx, const char *kind, const char *fmt, va_list ap);
} sle_ll_upper_ops;
#endif
