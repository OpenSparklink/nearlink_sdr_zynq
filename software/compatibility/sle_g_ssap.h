/* SPDX-License-Identifier: AGPL-3.0-only */
/* Minimal unencrypted G-side SSAP client for the PL_IO G node: CMTC
 * capability exchange, EXCHANGE_INFO (MTU), then optionally FIND_STRUCTURE
 * (property) -> WRITE_REQ -> WRITE_RSP. Same wire layout and WS63 handling
 * as the radio_gnode client, without pairing or interactive input. CPU0 only;
 * calls follow the sle_ll_upper_ops rules (queue only through the link). */
#ifndef SLE_G_SSAP_H
#define SLE_G_SSAP_H
#include <stddef.h>
#include <stdint.h>
#include "sle_link.h"
#include "sle_sdu.h"

#define SLE_G_SSAP_TX_MAX 96u
#define SLE_G_SSAP_TX_SLOTS 8u
#define SLE_G_SSAP_WRITE_MAX 48u
#define SLE_G_SSAP_WRITE_TIMEOUT_NS 5000000000LL

/* Caller allocates before radio setup; one entry per possible write. */
typedef struct {
    int64_t queued_k, response_k, queued_ns, response_ns;
    int verified, echo;
    char value[SLE_G_SSAP_WRITE_MAX + 1];
} sle_g_ssap_write_record;

typedef void (*sle_g_ssap_log)(void *ctx, const char *kind, const char *fmt, ...);
typedef struct {
    uint16_t mtu;                      /* requested MTU, >=23 */
    const char *write;                 /* NULL: stop after the MTU response; else 1..48 bytes */
    unsigned events, every, write_len; /* zero events preserves one-shot mode */
    sle_g_ssap_write_record *records;  /* ceil(events/every) entries */
} sle_g_ssap_cfg;
typedef struct {
    sle_g_ssap_cfg cfg;
    sle_g_ssap_log log;
    void *log_ctx;
    sle_sdu_rx sdu_rx;
    /* Queued bytes stay here until the link no longer references them. */
    uint8_t tx[SLE_G_SSAP_TX_SLOTS][SLE_G_SSAP_TX_MAX];
    unsigned tx_used[SLE_G_SSAP_TX_SLOTS];
    int cmtc_queued, probe_queued, validated, write_verified, failed;
    int state; /* 0 idle, 1 find sent, 2 write sent, 3 one-shot done, 4 stream ready */
    uint16_t peer_mtu, prop_handle;
    int64_t write_deadline_ns;
    int cmtc_rsp, cmtc_replied, last_slot;
    int tx_write_seq[SLE_G_SSAP_TX_SLOTS];
    unsigned writes_queued, rsp_verified, rsp_mismatch, timeouts;
    int64_t first_k, event_k, now_ns;
    const char *failure;
    char value[SLE_G_SSAP_WRITE_MAX + 1];
} sle_g_ssap;

/* cfg is validated here; returns -1 for an unusable configuration. */
int sle_g_ssap_init(sle_g_ssap *s, const sle_g_ssap_cfg *cfg, sle_g_ssap_log log, void *log_ctx);
/* At connection begin: drop all per-link state. */
void sle_g_ssap_begin(sle_g_ssap *s);
/* At link up: queue the CMTC capability request. */
void sle_g_ssap_link_up(sle_g_ssap *s, sle_link_t *l);
/* At each pre-event safe point; returns -1 with *reason set on failure. */
int sle_g_ssap_pre_event(sle_g_ssap *s,
                         sle_link_t *l,
                         unsigned valid,
                         int64_t now_ns,
                         const char **reason);
/* Authenticated, ARQ-deduplicated ptype-0 payload, in order. */
void sle_g_ssap_deliver(sle_g_ssap *s, sle_link_t *l, const uint8_t *p, size_t n);
/* Arrival CPU timestamp, set by the adapter before delivering an SDU. */
void sle_g_ssap_arrival(sle_g_ssap *s, int64_t k, int64_t now_ns);
int sle_g_ssap_tx_sequence(const sle_g_ssap *s, const uint8_t *data);
/* 1 once the configured exchange completed and nothing is pending. */
int sle_g_ssap_done(const sle_g_ssap *s);
#endif
