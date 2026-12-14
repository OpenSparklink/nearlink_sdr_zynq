/* SPDX-License-Identifier: AGPL-3.0-only */
/* G LL engine-owned state and CPU0 service contract for gnode_engine. No app, host,
 * IIO, pthread or staging type crosses this header. The platform adapter
 * retains radio/calibration ownership; LL uses the port and typed services. */
#ifndef SLE_LL_G_H
#define SLE_LL_G_H
#include <stddef.h>
#include <stdint.h>
#include "sle_ll_init.h"
#include "sle_ll_upper_ops.h"
#include "sle_radio_port.h"
#include "sle_g_timing.h"

#define SAMPLES_US(us) ((int64_t)(us) * 4)
#define CAL_TTL (RADIO_FS / 4)
#define RETUNE_LEAD SAMPLES_US(4500)
#define PEER_FRESH_NS 100000000LL
#define CFO_TTL (RADIO_FS / 4)
#define CFO_CHANGE_HZ 2000.0
#define RADIO_WITNESS_MISS_LIMIT 3
#define PAIRING_WITNESS_MARGIN SAMPLES_US(500)

typedef struct {
    const char *stage;
    int64_t mono, now, tx_slack, rx_slack, cal_sample;
    int submitted;
} sle_g_slack_trace;
typedef struct {
    int connect_seconds;
    /* Diagnostic only: a witness-miss run never terminates and the link is
     * never accepted, so such a run cannot pass. Replies still need a witness. */
    int witness_diag;
    int event0_only; /* finite event-0 check, never link-maintenance acceptance */
    sle_reply_backend_t backend;
} sle_ll_g_cfg;
/* Optional preloaded-channel measurement. Sample counts refer to the last selected
 * primary event; -1 denotes a milestone that event did not reach. */
typedef struct {
    uint8_t channels[7];
    unsigned count, hits, misses, tune_late, arm_late, rx_not_admitted, timeouts, rejected;
    unsigned miss_by_channel[76]; /* Emit counts after scanning, off the RX hot path. */
    int arm_aux_first;   /* Retained EVENT carries the RX seed in the running broadcast epoch. */
    int dynamic_aux;     /* All physical AUX channels have calibrated fastlock profiles. */
    int channel;
    int64_t request, response, leak_sync, rsp_sync, tx_begin, tx_ready;
    int64_t tune_start, recalled, armed, deadline, sync;
} sle_g_aux_probe;
/* Frame bytes are borrowed for the duration of issue. */
typedef struct {
    unsigned seq;
    int mhz, seed, connect;
    uint32_t lid, crc;
    int64_t rx_start, rx_end, tx_start;
    /* Frame body for PL modulation. Borrowed until issue returns. NULL means none.
     * A1 uses btype/ptype; connect (A2) uses frame_info, A2 control bits
     * 0..6 (type, empty, SN, NESN, flow, mgmt), and may have length 0. */
    const uint8_t *frame;
    size_t frame_len;
    uint8_t frame_btype, frame_ptype, frame_info;
} sle_ll_g_command;
/* Service returns only an identity-checked terminal and real peer RX.
 * peer payload is owned here through upper callbacks; self-RX is never peer. */
typedef struct {
    sle_frame_t peer;
    sle_rx_kind_t kind;
    uint8_t lmac_valid, lmac_bits, lmac_acked;
    uint8_t security_valid, mic_pass;
    uint64_t tx_counter, rx_counter;
    int played, flipped;
    int prepare_late; /* Proven not submitted, or a prepared job fenced by STOP. */
    int64_t anchor_ns, start_ns;
} sle_ll_g_event_result;
typedef struct sle_ll_g {
    sle_ll_g_cfg cfg;
    sle_radio_port port;
    sle_ll_upper_ops upper;
    radio_peer peer;
    uint8_t request[84];
    unsigned seq;
    int64_t deadline, connected_ns, last_peer_ns;
    int connecting, request_submitted, command_submitted, cleanup_failed, access_timing_verified;
    int64_t primary_sample;
    sle_g_aux_probe *aux_probe;
    int primary_pending;
    sle_radio_rx selected_primary;
    sle_access_plan_t selected_plan;
    int64_t primary_mono, primary_now;
    sle_g_slack_trace slack[5];
    unsigned n_slack;
    unsigned events, received, valid_received, misses, skipped;
    const char *reason;
    /* CPU0 services expose platform policy, logging and the retained integration
     * crypto adapter. The opaque ctx is never cast by LL. */
    void *service_ctx;
    const struct sle_ll_g_services *services;
} sle_ll_g;

/* A finite RX-only issue may return this without installing a window.
 * The caller skips this auxiliary event; no read or successful-arm claim. */
enum {
    SLE_LL_G_RX_NOT_ADMITTED = 1
};

typedef struct sle_ll_g_services {
    int (*live)(void *ctx);
    int (*interrupted)(void *ctx);
    void (*pause)(void *ctx);
    int64_t (*mono_ns)(void *ctx);
    int (*issue)(void *ctx, sle_ll_g_command *cmd, int64_t timeout_ns);
    int (*tune)(void *ctx, int tx, int mhz);
    int (*read_frame)(void *ctx, unsigned seq, sle_radio_rx *rx, int log_current);
    void (*frame_record)(void *ctx, unsigned seq, const sle_radio_rx *rx, int64_t mono_ns);
    int (*calibrate)(void *ctx);
    int (*cal_fresh)(void *ctx, int64_t sample, int64_t ttl);
    int64_t (*access_lead)(void *ctx);
    int64_t (*access_response_lead)(void *ctx, int need_tx_retune);
    int (*tx_index)(void *ctx, int64_t sync, int64_t tx_head, int64_t *start);
    int (*observe_cal)(void *ctx, int64_t tx, int64_t rx);
    void (*access_slack)(void *ctx,
                         const sle_access_plan_t *plan,
                         const char *stage,
                         int64_t now,
                         int64_t tx_slack,
                         int64_t rx_slack);
    void (*access_trace_flush)(void *ctx);
    int (*stop_radio)(void *ctx);
    /* Required only for explicit PL. Runs one bounded event, drains RX and
     * verifies hardware terminal/epoch/job/time before returning success.
     * FIRST is already EVENT_TIMER-authorized; SECOND prediction is NOT
     * authorization. The LL alone reconciles and completes the ledger. */
    int (*pl_event)(void *ctx,
                    const sle_link_t *link,
                    const sle_link_tx_t *tx,
                    sle_ll_g_event_result *result);
} sle_ll_g_services;

/* C call table for the trace formatter and the gateway timing configuration. */
typedef struct {
    unsigned block, access_depth;
    void (*record)(sle_ll_g *, const char *, const char *, ...);
} sle_ll_g_calls;
static inline void sle_ll_g_record(sle_ll_g *g, const char *kind, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    g->upper.trace(g->upper.ctx, kind, fmt, ap);
    va_end(ap);
}
static inline sle_ll_g_calls sle_ll_g_call_table(void) {
    return (sle_ll_g_calls){RADIO_BLOCK, RADIO_ACCESS_DEPTH, sle_ll_g_record};
}
int sle_ll_g_scan_with_calls(sle_ll_g *, sle_access_plan_t *, const sle_ll_g_calls *);
int sle_ll_g_access_peer_with_calls(sle_ll_g *, const sle_access_plan_t *, const sle_ll_g_calls *);
int sle_ll_g_connection_with_calls(sle_ll_g *, const sle_access_plan_t *, const sle_ll_g_calls *);
static inline int sle_ll_g_scan(sle_ll_g *g, sle_access_plan_t *plan) {
    sle_ll_g_calls calls = sle_ll_g_call_table();
    return sle_ll_g_scan_with_calls(g, plan, &calls);
}
static inline int sle_ll_g_access_peer(sle_ll_g *g, const sle_access_plan_t *plan) {
    sle_ll_g_calls calls = sle_ll_g_call_table();
    return sle_ll_g_access_peer_with_calls(g, plan, &calls);
}
static inline int sle_ll_g_connection(sle_ll_g *g, const sle_access_plan_t *plan) {
    sle_ll_g_calls calls = sle_ll_g_call_table();
    return sle_ll_g_connection_with_calls(g, plan, &calls);
}
#endif
