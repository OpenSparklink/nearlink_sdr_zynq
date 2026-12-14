/* SPDX-License-Identifier: AGPL-3.0-only */
/* sle_link.h - SLE connection-state link model: event loop, hop map,
 * SN/NESN ARQ, supervision timeout, control-plane updates at an instant.
 *
 * Pure protocol logic: no I/O, no clock reads, no allocation. The caller
 * supplies local time (ns, see sle_clock.h), encodes/decodes air frames with
 * sle_link_encode()/sle_link_decode(), and keeps pushed payload buffers alive
 * until the PDU is acknowledged (control PDUs built here are stored inline).
 *
 * Rules and their sources:
 *  - ARQ, frame type 1 (1-bit SN/NESN): GB/T 46803.1-2025 6.4.1.1 a-e. One
 *    outstanding PDU; a new PDU toggles SN, a retransmission repeats it;
 *    NESN = SN expected in the next peer data PDU.
 *  - Empty frames carry SN = 0 and their SN is ignored on receipt; only
 *    data PDUs consume a sequence number. Not stated in the standard;
 *    FACT from the attempt-8 WS63 recording (every empty frame of both
 *    sides has SN 0 while NESN toggles), see test_sle_link.c.
 *  - One event per event group (the WS63 value, event count 1). A missing or
 *    header-CRC-failed first-sender frame means the second sender stays
 *    silent (GB/T 46803.1-2025 6.4.1.3 unicast b); a missing reply means the next event retransmits
 *    (6.4.1.1 e/g). Multi-event groups and flow-controlled extra events are
 *    not modelled.
 *  - PL supports either order, independently of G/T role; software remains
 *    T second. first_second describes the signalling receiver (T).
 *  - Hop map update 0x0013 (Part 2 Table 49, 6.9): new map from the event
 *    whose slot is at or after the instant (inclusive). T refuses invalid
 *    content with 0x0003/0x0F; pending map/param collision uses 0x19
 *    (Table 22 controller busy, inferred). Link/pending state is preserved;
 *    CQ exhaustion reports queue_error. Wrong length receives 0x000C.
 *    Reply-profile instants must align to a group start; profileless legacy
 *    off-grid acceptance and expired-instant INSTANT_PASSED stops remain.
 *  - Asynchronous link parameter update indication 0x003A (Part 2 Table
 *    75/76): ref slot = start slot of the last event group with the old
 *    parameters; the first new event starts offset old slots later. When the
 *    new scheduling slot is not 125 us the slot numbering restarts at 0 there
 *    (Table 76 text; HYPOTHESIS for hop/whitening use).
 *  - Link disconnect indication 0x001E (Part 2 Table 71/72).
 *  - Control PDUs generated here (0x0013/0x003A/0x001E) are sent before any
 *    queued upper-layer PDU (FIFO among themselves), so an instant is not
 *    overtaken by queued data (design choice).
 *  - Supervision: DOWN(reason 7, "connection timeout") when an event would
 *    start more than timeout after the last reply with a valid header.
 *    Starting the timer at event 0 is an INFERENCE.
 *  - A T-role receiver that gets an update whose instant has already passed
 *    goes DOWN with SLE_LINK_REASON_INSTANT_PASSED (policy; the standard
 *    does not say).
 *  - A second sender acknowledges disconnect in this event; a first sender
 *    stops immediately. Deferred final ACK is not implemented (policy).
 * docs/research/sle-link-model-2026-09-26.md has the full derivation.
 */
#ifndef SLE_LINK_H
#define SLE_LINK_H

#include <stddef.h>
#include <stdint.h>

#include "sle_clock.h"
#include "sle_reply_gate.h"
#include "sle_reply_admission.h"
#include "sle_phy.h"
#include "sle_ll_proc.h"

#ifdef __cplusplus
extern "C" {
#endif

#define SLE_LINK_QUEUE_MAX 1024
#define SLE_LINK_CTRL_MAX 30 /* largest control PDU built here: 3 + 27 */
#define SLE_LINK_CQ_MAX 32   /* link-generated control PDUs waiting */
/* Part F 6.2.18/6.3.2.1 requires >= 1 group; WS63 capability study
 * 3-connection-control.md recommends >= 6. One event per group here. */
#define SLE_PARAM_INSTANT_GROUPS 6

enum {
    SLE_CTRL_HOPMAP_UPDATE = 0x0013,
    SLE_CTRL_DISCONNECT = 0x001E,
    SLE_CTRL_PARAM_REQ = 0x0020,
    SLE_CTRL_PARAM_RSP = 0x0021,
    SLE_CTRL_PARAM_UPDATE = 0x003A
};
enum {
    SLE_PTYPE_DATA = 0,
    SLE_PTYPE_CTRL = 3
};
enum {
    SLE_LINK_REASON_TIMEOUT = 7,
    SLE_LINK_REASON_INSTANT_PASSED = 0xF0,
    SLE_LINK_REASON_BAD_UPDATE = 0xF1
};

typedef enum {
    SLE_LINK_ROLE_G = 0,
    SLE_LINK_ROLE_T = 1
} sle_link_role_t;
typedef enum {
    SLE_LINK_FIRST,
    SLE_LINK_SECOND
} sle_link_order_t;
typedef enum {
    SLE_TX_EVENT_TIMER,
    SLE_TX_CURRENT_RX
} sle_link_tx_source_t;
typedef enum {
    SLE_TX_NONE,
    SLE_TX_PREPARED,
    SLE_TX_SUBMITTED,
    SLE_TX_COMPLETED,
    SLE_TX_ACKED,
    SLE_TX_CANCELLED
} sle_link_tx_state_t;
typedef struct {
    uint32_t lid, crc_init;
    uint16_t pdu_max, max_time_offset;
} sle_link_direction_t;

/* State mirrored from committed LMAC receipts. */
typedef struct {
    uint8_t tx_sn;   /* SN of the outstanding / next data PDU */
    uint8_t rx_nesn; /* SN expected in the next peer data PDU */
    uint8_t has_cur; /* a data PDU is outstanding */
} sle_arq_t;

/* ---- Control-plane codecs (2 B type LE, 1 B length, data) ----
 * 0x003A: Table 75 lists fields totalling 136 bits (17 B) but states 120 bits
 * (15 B). Keep the 17-byte WS63-compatible field list (part-G-ch6.3a.md).
 * 0x0020/0x0021 share sle_param_req_t (Tables 77-80), all fields LE. */
typedef struct {
    uint32_t ref_slot; /* 32-bit field, 30-bit value */
    uint16_t offset_slots;
    uint16_t period_slots;
    uint16_t intra_gap_us;
    uint16_t inter_gap_us; /* inter-event and inter-group gap */
    uint16_t latency_groups;
    uint16_t timeout_10ms;
    uint8_t sched_slot;   /* 3 bits, 0..4 = 25..125 us */
    uint8_t first_second; /* 1 bit */
} sle_param_update_t;

size_t
sle_ctrl_param_req_build(uint16_t opcode, const sle_param_req_t *p, uint8_t *out, size_t cap);
int sle_ctrl_param_req_parse(uint16_t opcode, const uint8_t *pdu, size_t n, sle_param_req_t *p);
size_t sle_ctrl_param_update_build(const sle_param_update_t *p, uint8_t *out, size_t cap);
int sle_ctrl_param_update_parse(const uint8_t *pdu, size_t n, sle_param_update_t *p);
size_t sle_ctrl_hopmap_build(const uint8_t map[10], uint32_t instant, uint8_t *out, size_t cap);
int sle_ctrl_hopmap_parse(const uint8_t *pdu, size_t n, uint8_t map[10], uint32_t *instant);
size_t sle_ctrl_disconnect_build(uint32_t lid, uint8_t reason, uint8_t *out, size_t cap);
int sle_ctrl_disconnect_parse(const uint8_t *pdu, size_t n, uint32_t *lid, uint8_t *reason);

/* ---- Link ---- */
typedef struct {
    const uint8_t *data; /* caller buffer, or NULL: use inl */
    uint16_t len;
    uint8_t ptype;
    uint8_t is_disc;
    uint8_t reason;
    uint8_t is_proc;     /* request or responder PDU owned by sle_ll_proc */
    uint32_t request_id; /* zero for responses; matches proc.request.id */
    uint8_t inl[SLE_LINK_CTRL_MAX];
} sle_link_pdu_t;

typedef struct {
    int active;
    int acked; /* G: actual ARQ acknowledgement of the queued 0x003A */
    int64_t k_ref;
    sle_param_update_t p;
} sle_link_pend_param_t;

typedef struct {
    int active;
    int acked;               /* exact 0x0013 payload, actual ARQ acknowledgement */
    int64_t k_sent, k_acked; /* -1 until actual transmission / acknowledgement */
    uint32_t instant;
    uint8_t map[10];
} sle_link_pend_map_t;

typedef struct {
    sle_link_role_t role;
    sle_link_order_t local_order;
    uint64_t config_generation;
    unsigned connection_id;
    sle_link_tx_state_t tx_state;
    int reply_profile_enabled;
    sle_reply_backend_t reply_backend; /* retained across control updates */
    sle_tx_indication_t reply_profile;
    sle_conn_sched_t s; /* current schedule segment */
    int64_t k_first;    /* global index of s's local event 0 */
    uint32_t crc_init;
    int64_t last_k; /* last event used (-1 before the first) */
    sle_time_ns_t last_t_ns;
    int have_event;            /* last_k is valid for rx */
    int rx_hdr_ok;             /* observation only; cannot grant TX by itself */
    sle_reply_gate reply_gate; /* current RX token and terminal group state */
    int reply_once;            /* second sender: ACK in this event only */
    sle_arq_t arq;
    sle_link_pdu_t cur;
    uint32_t cur_sent; /* transmissions of cur so far */
    sle_link_pdu_t q[SLE_LINK_QUEUE_MAX];
    uint32_t q_head, q_len;
    sle_link_pdu_t cq[SLE_LINK_CQ_MAX]; /* sent before q (control has priority) */
    uint32_t cq_head, cq_len;
    uint32_t cq_deferred; /* new PL SECOND responses: next event, after loaded TX */
    sle_ll_proc proc;
    sle_time_ns_t last_valid_ns;
    int down;
    uint8_t down_reason;
    uint16_t compact_grants[2]; /* initial terminal-derived windows, zero for explicit grants */
    sle_link_pend_param_t pend_param;
    sle_link_pend_map_t pend_map;
    int phy_indications, phy_instant_capable, rx_no_pilot, phy_pending;
    uint32_t phy_instant, phy_fields;
    /* statistics */
    uint32_t n_tx, n_retx, n_ack, n_deliver, n_dup, n_badbody, n_miss;
} sle_link_t;

typedef struct {
    uint8_t what;
    int64_t k;
} sle_link_apply_t; /* what: 1 param, 2 hopmap, 3 PHY */

typedef struct {
    sle_conn_event_t ev; /* ev.k is the global event index */
    int64_t k;
    uint8_t ptype, empty, sn, nesn, flow;
    const uint8_t *data; /* valid until the next call on the link */
    uint16_t len;
    uint8_t mic_bytes; /* Added by the PL cipher, absent from data/len. */
    int retx;          /* this data PDU was sent before */
    uint64_t config_generation;
    unsigned connection_id;
    sle_link_tx_source_t source;
    const sle_link_t *owner;
    sle_link_apply_t apply[4];
    int n_apply;
    sle_ll_request_record request; /* sent (software), or timeout at prepare */
    int down;                      /* 1: no frame; link is (now) down */
} sle_link_tx_t;

static inline unsigned sle_link_tx_wire_length(const sle_link_tx_t *tx) {
    return tx->empty ? 0 : (unsigned)tx->len + tx->mic_bytes;
}

typedef enum {
    SLE_RX_NONE = 0,
    SLE_RX_HDRFAIL = 1,
    SLE_RX_BODYFAIL = 2,
    SLE_RX_OK = 3
} sle_rx_kind_t;

typedef struct {
    sle_rx_kind_t kind;
    uint8_t empty, sn, nesn, flow, ptype;
    const uint8_t *data;
    uint16_t len;
    uint8_t lmac_valid, lmac_bits, lmac_acked;
} sle_link_rx_t;

typedef struct {
    uint8_t acked, acked_sn, deliver, dup, badbody;
    int went_down;       /* link went down while handling this frame */
    const uint8_t *data; /* delivered payload (points into rx->data) */
    uint16_t len;
    uint8_t ptype;
    sle_ll_proc_record ctrl; /* delivered control decision; duplicates have none */
} sle_link_rx_out_t;

/* sched: from sle_conn_sched_init(); crc_init: negotiated 32-bit value. */
int sle_link_set_reply_profile_backend(sle_link_t *l,
                                       const sle_tx_indication_t *profile,
                                       sle_reply_backend_t backend);
int sle_link_t_set_reply_profile_backend(sle_link_t *l,
                                         const sle_tx_indication_t *profile,
                                         sle_reply_backend_t backend);
void sle_link_init(sle_link_t *l,
                   sle_link_role_t role,
                   const sle_conn_sched_t *s,
                   uint32_t crc_init);
/* Initialized, non-NULL links and outputs; caller owns the link's thread.
 * RX readiness means a current event exists, not that T may transmit.
 * Duplicate classification is for a nonempty PDU before sle_link_on_rx(). */
int sle_link_ready_for_rx(const sle_link_t *l);
int sle_link_rx_duplicate(const sle_link_t *l, uint8_t sn);
/* True while an external caller-owned buffer is queued or outstanding.
 * Link-generated control PDUs are stored inline and never reference it. */
int sle_link_buffer_referenced(const sle_link_t *l, const uint8_t *data);
/* data_queued counts only waiting caller PDUs; idle also checks generated
 * controls, a pending local procedure and the unacknowledged current PDU,
 * even after link down. */
int sle_link_idle(const sle_link_t *l);
uint32_t sle_link_data_queued(const sle_link_t *l);
/* Value snapshots. Adjusting the anchor changes only the current schedule's
 * t0_ns; the caller must ensure the signed sum is representable. */
void sle_link_get_schedule(const sle_link_t *l, sle_conn_sched_t *out);
/* Read-only telemetry; each view copies only fields needed by the caller. */
typedef struct {
    uint32_t n_tx, n_retx, n_ack, n_deliver, n_dup, n_badbody, n_miss;
    uint32_t data_queued, control_queued;
    int has_current, current_sent, current_control;
} sle_link_metrics;
typedef struct {
    uint32_t n_requests, n_answered, n_rejected, n_req_unknown, n_timeout;
    uint32_t n_rx, n_queued, n_queue_failed, n_fresh, n_ack;
    int request_pending, crypto_window;
    sle_ll_request_record request;
    sle_ll_proc_record last;
} sle_link_procedures;
typedef struct {
    sle_conn_sched_t schedule;
    sle_tx_indication_t profile;
    sle_reply_backend_t backend;
    sle_link_order_t order;
    uint64_t generation;
} sle_link_configuration;
void sle_link_get_metrics(const sle_link_t *l, sle_link_metrics *out);
void sle_link_get_procedures(const sle_link_t *l, sle_link_procedures *out);
void sle_link_get_configuration(const sle_link_t *l, sle_link_configuration *out);
void sle_link_get_pending_param(const sle_link_t *l, sle_link_pend_param_t *out);
void sle_link_get_pending_map(const sle_link_t *l, sle_link_pend_map_t *out);
void sle_link_note_peer_time(sle_link_t *l, int64_t ns);
void sle_link_enable_phy_indications(sle_link_t *l, int rx_mcs8, int rx_no_pilot);
uint32_t sle_link_crc_init(const sle_link_t *l);
int sle_link_is_down(const sle_link_t *l);
uint8_t sle_link_down_reason(const sle_link_t *l);
int64_t sle_link_last_event(const sle_link_t *l);
void sle_link_adjust_anchor(sle_link_t *l, sle_time_ns_t err_ns);
/* Transfer a successfully observed offset after this event's completion.
 * See sle_clock.h for the inferred policy. Disabled/G-first/T-role is a
 * byte-preserving no-op. Returns -1 for inexact conversion or overflow. */
int sle_link_follow_peer_anchor(sle_link_t *l, sle_peer_clock_t *c, uint32_t fs_hz, int enabled);
/* Side-effect-free header admission check. It neither receives the header
 * nor grants/consumes a T reply token; sle_link_on_rx() remains required. */
int sle_link_rx_header_allowed(const sle_link_t *l);
/* T reply-profile queries after installing a reply profile. */
uint16_t sle_link_first_pdu_max(const sle_link_t *l);
int sle_link_reply_frame_budget(const sle_link_t *l,
                                uint32_t rx_len,
                                int rx_empty,
                                uint32_t tx_len,
                                int tx_empty);
/* Locally initiate feature (0x000A), version (0x000D), length (0x000E), or power (0x0019)
 * using link-derived local values and cq/normal ARQ. Returns -1 without
 * queueing if unsupported, down, queue full, timeout <= 0, or already pending.
 * Engineering policy (the standard is silent): ONE local procedure at a
 * time, including the queued period. Queue calls belong at a pre-event safe point. proc.request_timeout_ns defaults to
 * 40 s (WS63 observation), configurable before request; starts at first
 * actual TX event, checked at event_prepare against the selected event time
 * (PL schedules consecutive events with now_ns=0).
 * Timeout closes the procedure, NEVER disconnects or cancels ARQ; the upper
 * layer decides. An unacknowledged PDU still retries and keeps LL non-idle.
 * proc.request is a snapshot after queue, first TX and close. Capture it
 * before issuing another request. RX closes also appear in out.ctrl.request;
 * event_prepare returns timeout in tx.request; software TX returns sent there.
 * PL sent records become visible in proc.request at tx_complete (actual take).
 * k_sent/k_answered/k_closed are event indices, -1 when absent; outcome stays
 * pending until closed. Counters count successful queues and each close once.
 * No transaction ID exists on air: after timeout a late matching response
 * cannot be distinguished from a response to a subsequent same-opcode request.
 */
int sle_link_ll_request(sle_link_t *l, uint16_t opcode);
/* Same one-outstanding lifecycle/cq as ll_request; role selects the answer
 * (G: 0x0021, T: accepted 0x003A). No parallel procedure state. */
int sle_link_param_request(sle_link_t *l, const sle_param_req_t *p);
/* Pure chooser/admission, usable by either role and by pre-event callers.
 * current_k is the RX event, or the event about to transmit the indication.
 * It does not queue, reserve an instant, or start a request. */
int sle_link_param_choose(const sle_link_t *l,
                          const sle_param_req_t *request,
                          int64_t current_k,
                          sle_param_update_t *out);
/* Raw data/unknown control queue only; never starts a local procedure.
 * Returns 0, or -1 (queue full / bad length / ptype). */
int sle_link_push(sle_link_t *l, uint8_t ptype, const uint8_t *data, uint16_t len);
/* G only. Return 0 when queued, -1 when rejected (see sle_link.c). */
int sle_link_hopmap_update(sle_link_t *l, const uint8_t map[10], uint32_t instant);
/* Current map widened to min (2..76), six groups after current_k. Pure
 * selection; only the supported 125-us base-slot schedule is admitted. */
int sle_link_hopmap_choose(const sle_link_t *l,
                           unsigned min,
                           int64_t current_k,
                           uint8_t map[10],
                           uint32_t *instant);
int sle_link_param_update(sle_link_t *l, const sle_param_update_t *p);
int sle_link_disconnect(sle_link_t *l, uint8_t reason);

/* Ordered PL API: preparation never counts as transmission. Source, event and
 * generation bind the single-use authorization. Completion needs a matching
 * driver terminal result with actual take; a submitted job is not an ACK.
 * Software authorization is NOT rechecked at the DAC release edge (explicit load/fire). */
void sle_link_direction(const sle_link_t *l, int tx, sle_link_direction_t *out);
int sle_link_event_prepare(sle_link_t *l, sle_time_ns_t now, int64_t lead, sle_link_tx_t *tx);
int sle_link_first_tx_prepare(sle_link_t *l, sle_link_tx_t *tx);
int sle_link_lmac_second_prepare(sle_link_t *l, sle_link_tx_t *tx);
int sle_link_lmac_second_complete(sle_link_t *l,
                                  const sle_link_tx_t *offered,
                                  const sle_link_rx_out_t *rx);
int sle_link_tx_authorize(sle_link_t *l,
                          const sle_link_tx_t *tx,
                          sle_time_ns_t now,
                          sle_time_ns_t target,
                          sle_time_ns_t occupied_end);
int sle_link_tx_complete(sle_link_t *l, const sle_link_tx_t *tx);
void sle_link_event_cancel(sle_link_t *l);

/* G: choose the first event after the last one whose preamble starts at or
 * after now+lead, apply updates that became due, check supervision and build
 * the frame. Returns 0 with a frame, 1 when the link is down. */
int sle_link_g_prepare(sle_link_t *l, sle_time_ns_t now_ns, int64_t lead_ns, sle_link_tx_t *tx);
/* T: choose the event to listen to (same selection rule; tx->ev only). */
int sle_link_t_listen(sle_link_t *l, sle_time_ns_t now_ns, int64_t lead_ns, sle_link_tx_t *tx);
/* Both roles: the peer frame of the current event. */
void sle_link_on_rx(sle_link_t *l, const sle_link_rx_t *rx, sle_link_rx_out_t *out);

/* Event k (global index) under the current schedule and map. */
void sle_link_event(const sle_link_t *l, int64_t k, sle_conn_event_t *ev);

/* Air bits (from the sync word) for a prepared frame. Returns bit count or 0. */
size_t
sle_link_encode(const sle_link_t *l, const sle_link_tx_t *tx, uint8_t *out_bits, size_t cap_bits);
/* Decode sync-aligned bits of the peer frame in event ev; fills rx and keeps
 * its payload in frame->payload. */
void sle_link_decode(const sle_link_t *l,
                     const sle_conn_event_t *ev,
                     const uint8_t *bits,
                     size_t avail,
                     sle_frame_t *frame,
                     sle_link_rx_t *rx);

#ifdef __cplusplus
}
#endif
#endif /* SLE_LINK_H */
